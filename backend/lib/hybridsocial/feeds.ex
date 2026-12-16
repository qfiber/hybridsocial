defmodule Hybridsocial.Feeds do
  @moduledoc """
  The Feeds context. Provides timeline/feed queries with cursor-based pagination,
  visibility enforcement, and block/mute filtering.
  """
  import Ecto.Query

  alias Hybridsocial.Repo
  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Social.{Post, Follow, Block, Boost, List, ListMember}
  alias Hybridsocial.Feeds.Visibility
  alias Hybridsocial.Feeds.AlgorithmResolver
  alias Hybridsocial.Feeds.Algorithms.Chronological
  alias Hybridsocial.Cache.FeedCache

  @default_limit 20
  @max_limit 40

  # ---------------------------------------------------------------------------
  # Home Timeline
  # ---------------------------------------------------------------------------

  @doc """
  Returns the home timeline for the given identity: posts from accounts the user
  follows (accepted follows) plus boosts from followed accounts, in reverse
  chronological order with cursor-based pagination.

  Excludes soft-deleted posts and posts from blocked/muted accounts.

  ## Options
    * `:limit`  - max number of posts to return (default 20, max 40)
    * `:max_id` - return posts with id less than this value (older)
    * `:min_id` - return posts with id greater than this value (newer)
    * `:since_id` - return posts with id greater than this value (newest first)
  """
  def home_timeline(identity_id, opts \\ []) do
    algorithm = AlgorithmResolver.impl(opts)

    # The cache is one slot per identity, so it can hold only one algorithm's
    # page. Sharing it served Latest's posts on Top's first page, and Top's
    # cursor then didn't resolve. The controller caches each algorithm's
    # serialized page under its own key.
    if algorithm == Chronological and cacheable?(opts) do
      case safe_cache_get(fn -> FeedCache.get_home_timeline(identity_id) end) do
        nil ->
          result = algorithm.home_feed(identity_id, opts)
          safe_cache_set(fn -> FeedCache.set_home_timeline(identity_id, result) end)
          result

        cached ->
          cached
      end
    else
      algorithm.home_feed(identity_id, opts)
    end
  end

  # ---------------------------------------------------------------------------
  # Public Timeline
  # ---------------------------------------------------------------------------

  @doc """
  Returns the public timeline: all local public posts in reverse chronological
  order with cursor-based pagination.

  Excludes soft-deleted posts and replies (unless `include_replies: true`).

  ## Options
    * `:limit`           - max number of posts (default 20, max 40)
    * `:max_id`          - return posts older than this id
    * `:min_id`          - return posts newer than this id
    * `:since_id`        - return posts newer than this id
    * `:include_replies` - include replies (default false)
    * `:local_only`      - only local posts (default true, reserved for federation)
  """
  def public_timeline(opts \\ []) do
    # Explore's sort control (and the standalone Trending tab) picks the order
    # via `:sort` — "trending" | "newest" (default) | "oldest".
    #
    # "trending" routes through the shared Trending algorithm (Explore's
    # precomputed Trending feed, viewer-filtered on read), the same feed Home's
    # "Top" uses, scoped to local authors when opts carries `local_only: true`.
    # Bypasses the chronological FeedCache; the controller caches the
    # serialized page under a sort-specific key.
    case Keyword.get(opts, :sort) do
      "trending" ->
        Hybridsocial.Feeds.Algorithms.Trending.home_feed(Keyword.get(opts, :viewer_id), opts)

      _ ->
        public_timeline_chrono(opts)
    end
  end

  defp public_timeline_chrono(opts) do
    local_only = Keyword.get(opts, :local_only, true)
    newest? = Keyword.get(opts, :sort) in [nil, "newest"]

    # Only the default (newest + local_only) path is cached — the cache key is a
    # single "feed:public" slot, so mixing in oldest-first or non-local results
    # would poison the local tab for everyone. Anonymous requests see a different
    # feed, without locked accounts, so they stay out of the slot in both directions.
    anonymous? = is_nil(Keyword.get(opts, :viewer_id))

    if newest? and local_only and cacheable?(opts) and not anonymous? do
      case safe_cache_get(fn -> FeedCache.get_public_timeline() end) do
        nil ->
          result = fetch_public_timeline(opts)
          safe_cache_set(fn -> FeedCache.set_public_timeline(result) end)
          result

        cached ->
          cached
      end
    else
      fetch_public_timeline(opts)
    end
  end

  defp fetch_public_timeline(opts) do
    limit = parse_limit(opts)
    include_replies = Keyword.get(opts, :include_replies, false)
    local_only = Keyword.get(opts, :local_only, true)
    viewer_id = Keyword.get(opts, :viewer_id)

    query =
      Post
      |> where([p], p.visibility == "public")
      |> where([p], is_nil(p.deleted_at))
      # Admin-hidden posts stay accessible by permalink but drop out
      # of every public timeline — same intent as soft-delete, but
      # recoverable with a single admin unhide.
      |> where([p], is_nil(p.hidden_at))
      |> exclude_unpublished()
      |> maybe_exclude_replies(include_replies)
      |> apply_cursor_filters(opts)
      |> Visibility.apply_suspension_filter()
      |> Visibility.apply_silence_filter()
      |> Visibility.apply_blocked_hashtag_filter()
      |> Visibility.apply_shadow_ban_filter(viewer_id)
      |> Visibility.exclude_locked_for_anonymous(viewer_id)
      |> maybe_filter_local(local_only)
      |> apply_public_order(Keyword.get(opts, :sort))
      |> limit(^limit)
      |> preload([:identity, :quote])

    Repo.all(query)
  end

  # Order by the thread-bump timestamp (falls back to published_at, then
  # inserted_at so nothing sorts as NULL and drops off the end). `id` is the
  # tie-breaker for the many-same-second case; deterministic + matches the
  # keyset cursor (`lookup_activity_cursor`), so ascending "oldest" paginates
  # accurately via `min_id` just as newest does via `max_id`.
  defp apply_public_order(query, "oldest") do
    order_by(query, [p],
      asc: coalesce(p.last_activity_at, coalesce(p.published_at, p.inserted_at)),
      asc: p.id
    )
  end

  defp apply_public_order(query, _newest) do
    order_by(query, [p],
      desc: coalesce(p.last_activity_at, coalesce(p.published_at, p.inserted_at)),
      desc: p.id
    )
  end

  # Restrict a post query to authors hosted on this instance. Local
  # identities have `ap_actor_url` starting with our actor prefix;
  # remote ones have their origin host. Nil is treated as local so a
  # freshly-created local row with a lazily-populated URL still
  # surfaces on the local timeline.
  defp maybe_filter_local(query, false), do: query

  defp maybe_filter_local(query, true) do
    # Filter to locally-hosted authors by the is_local flag, NOT the
    # actor-URL prefix: imported (legacy Pleroma) local users live at
    # /users/<nick>, not the native /actors/<uuid>, so a prefix match
    # wrongly excludes them and empties the local timeline.
    from p in query,
      join: i in Identity,
      on: i.id == p.identity_id,
      where: i.is_local == true
  end

  # Scheduled/unpublished posts (published_at IS NULL) must never appear in
  # any timeline — only in the author's dedicated scheduled view. Without
  # this a scheduled post leaks into every feed until the worker publishes it.
  defp exclude_unpublished(query) do
    where(query, [p], not is_nil(p.published_at))
  end

  # ---------------------------------------------------------------------------
  # Account Timeline
  # ---------------------------------------------------------------------------

  @doc """
  Returns the timeline for a specific account. Visibility depends on the
  relationship between the account and the viewer.

  - If the viewer is the account owner: show all own posts
  - If the viewer follows the account: show public + followers-only posts
  - Otherwise: show public posts only
  - If the viewer is blocked by the account: return empty list

  ## Options
    * `:limit`           - max number of posts (default 20, max 40)
    * `:max_id`          - return posts older than this id
    * `:min_id`          - return posts newer than this id
    * `:since_id`        - return posts newer than this id
    * `:exclude_replies` - exclude replies (default false)
    * `:exclude_boosts`  - exclude boosts (default false)
    * `:only_media`      - only posts with media type (default false)
    * `:pinned`          - only pinned posts (default false)
  """
  def account_timeline(identity_id, viewer_id \\ nil, opts \\ []) do
    # If the viewer is blocked by this account, return nothing
    if viewer_id && blocked_by?(identity_id, viewer_id) do
      []
    else
      limit = parse_limit(opts)
      exclude_replies = Keyword.get(opts, :exclude_replies, false)
      only_media = Keyword.get(opts, :only_media, false)
      pinned = Keyword.get(opts, :pinned, false)

      query =
        Post
        |> where([p], p.identity_id == ^identity_id)
        |> where([p], is_nil(p.deleted_at))
        |> exclude_unpublished()
        |> Visibility.apply_suspension_filter()
        |> apply_account_visibility(identity_id, viewer_id)
        |> maybe_exclude_replies(not exclude_replies)
        |> maybe_only_media(only_media)
        |> maybe_only_pinned(pinned)
        |> apply_cursor_filters(opts)
        |> order_by([p], desc: p.inserted_at)
        |> limit(^limit)
        |> preload([:identity, :quote])

      posts = Repo.all(query)

      exclude_boosts = Keyword.get(opts, :exclude_boosts, false)

      if exclude_boosts do
        posts
      else
        # Also include boosts by this identity
        boosts =
          Boost
          |> where([b], b.identity_id == ^identity_id)
          |> where([b], is_nil(b.deleted_at))
          |> join(:inner, [b], p in Post, on: b.post_id == p.id and is_nil(p.deleted_at))
          |> Visibility.apply_boost_suspension_filter()
          |> exclude_boosts_of_locked(viewer_id)
          |> apply_boost_cursor_filters(opts)
          |> order_by([b], desc: b.inserted_at)
          |> limit(^limit)
          |> preload([b, p], post: {p, [:identity, :quote]})
          |> preload(:identity)
          |> Repo.all()

        merge_timeline_entries(posts, boosts)
        |> Enum.take(limit)
      end
    end
  end

  defp exclude_boosts_of_locked(query, nil) do
    locked = from(i in Identity, where: i.is_locked == true, select: i.id)
    where(query, [_b, p], p.identity_id not in subquery(locked))
  end

  defp exclude_boosts_of_locked(query, _viewer_id), do: query

  # ---------------------------------------------------------------------------
  # Hashtag Timeline
  # ---------------------------------------------------------------------------

  @doc """
  Returns public posts containing a specific hashtag in reverse chronological
  order with cursor-based pagination.

  Only public, non-deleted posts are included.

  ## Options
    * `:limit`    - max number of posts (default 20, max 40)
    * `:max_id`   - return posts older than this id
    * `:min_id`   - return posts newer than this id
    * `:since_id` - return posts newer than this id
  """
  def hashtag_timeline(hashtag, opts \\ []) do
    if Hybridsocial.Moderation.hashtag_hidden?(hashtag) do
      []
    else
      fetch_hashtag_timeline(hashtag, opts)
    end
  end

  defp fetch_hashtag_timeline(hashtag, opts) do
    limit = parse_limit(opts)
    viewer_id = Keyword.get(opts, :viewer_id)

    # The indexed join table, not a content scan: ILIKE read every post for each
    # prewarmed tag, and matched `#linuxmint` under `#linux`.
    tagged_post_ids =
      from(ph in "post_hashtags",
        join: h in Hybridsocial.Social.Hashtag,
        on: h.id == ph.hashtag_id,
        where: h.name == ^String.downcase(hashtag),
        select: ph.post_id
      )

    query =
      Post
      |> where([p], p.visibility == "public")
      |> where([p], is_nil(p.deleted_at))
      |> exclude_unpublished()
      |> where([p], p.id in subquery(tagged_post_ids))
      |> apply_cursor_filters(opts)
      |> Visibility.apply_suspension_filter()
      |> Visibility.apply_silence_filter()
      |> Visibility.apply_blocked_hashtag_filter()
      |> Visibility.apply_shadow_ban_filter(viewer_id)
      |> maybe_exclude_locked(viewer_id, opts)
      |> order_by([p], desc: p.inserted_at)
      |> limit(^limit)
      |> preload([:identity, :quote])

    Repo.all(query)
  end

  # `include_locked: true` is for the snapshots shared with logged-in members.
  defp maybe_exclude_locked(query, viewer_id, opts) do
    if Keyword.get(opts, :include_locked, false) do
      query
    else
      Visibility.exclude_locked_for_anonymous(query, viewer_id)
    end
  end

  # ---------------------------------------------------------------------------
  # List Timeline
  # ---------------------------------------------------------------------------

  @doc """
  Returns the list timeline: posts from accounts in the specified list.
  The viewer must own the list.

  ## Options
    * `:limit`           - max number of posts (default 20, max 40)
    * `:max_id`          - return posts older than this id
    * `:min_id`          - return posts newer than this id
    * `:since_id`        - return posts newer than this id
  """
  def list_timeline(list_id, viewer_id, opts \\ []) do
    # Verify the viewer owns the list
    list =
      List
      |> where([l], l.id == ^list_id and l.identity_id == ^viewer_id)
      |> Repo.one()

    case list do
      nil ->
        {:error, :not_found}

      _list ->
        limit = parse_limit(opts)

        member_ids =
          ListMember
          |> where([lm], lm.list_id == ^list_id)
          |> select([lm], lm.target_identity_id)

        query =
          Post
          |> where([p], p.identity_id in subquery(member_ids))
          |> where([p], is_nil(p.deleted_at))
          |> exclude_unpublished()
          |> apply_cursor_filters(opts)
          # Anyone can be put on a list, so being on it grants nothing.
          |> Visibility.apply_post_visibility(viewer_id)
          |> Visibility.apply_suspension_filter()
          |> Visibility.apply_block_filter(viewer_id)
          |> Visibility.apply_mute_filter(viewer_id)
          |> order_by([p], desc: p.inserted_at)
          |> limit(^limit)
          |> preload([:identity, :quote])

        {:ok, Repo.all(query)}
    end
  end

  # ---------------------------------------------------------------------------
  # Global Timeline
  # ---------------------------------------------------------------------------

  @doc """
  Returns the global timeline: all public posts (local + federated) in reverse
  chronological order with cursor-based pagination.

  This is similar to the public timeline but without the `local_only` restriction.
  Federated posts will appear here once federation is working.

  ## Options
    * `:limit`           - max number of posts (default 20, max 40)
    * `:max_id`          - return posts older than this id
    * `:min_id`          - return posts newer than this id
    * `:since_id`        - return posts newer than this id
    * `:include_replies` - include replies (default false)
  """
  def global_timeline(opts \\ []) do
    # Explore's sort control also drives Global: "trending" is the whole
    # Trending feed (no local_only), while "newest"/"oldest" order
    # chronologically.
    case Keyword.get(opts, :sort) do
      "trending" ->
        Hybridsocial.Feeds.Algorithms.Trending.home_feed(Keyword.get(opts, :viewer_id), opts)

      _ ->
        global_timeline_chrono(opts)
    end
  end

  defp global_timeline_chrono(opts) do
    limit = parse_limit(opts)
    include_replies = Keyword.get(opts, :include_replies, false)
    viewer_id = Keyword.get(opts, :viewer_id)

    query =
      Post
      |> where([p], p.visibility == "public")
      |> where([p], is_nil(p.deleted_at))
      |> where([p], is_nil(p.hidden_at))
      |> exclude_unpublished()
      |> maybe_exclude_replies(include_replies)
      # A remote `published` is whatever the sender claims; a future date would
      # otherwise pin the post to the top of this feed.
      |> where([p], coalesce(p.published_at, p.inserted_at) <= ^DateTime.utc_now())
      |> apply_global_cursor_filters(opts)
      |> Visibility.apply_suspension_filter()
      |> Visibility.apply_silence_filter()
      |> Visibility.apply_blocked_hashtag_filter()
      |> Visibility.apply_shadow_ban_filter(viewer_id)
      |> maybe_exclude_locked(viewer_id, opts)
      |> apply_global_order(Keyword.get(opts, :sort))
      |> limit(^limit)
      |> preload([:identity, :quote])

    Repo.all(query)
  end

  # Strict chronological order by *post time*. Deliberately does NOT coalesce
  # last_activity_at first (a reply/boost shouldn't bump an old post above a
  # fresh one on a global timeline). published_at when set (scheduled posts
  # surface at their intended time), else inserted_at for inbound/legacy rows.
  defp apply_global_order(query, "oldest") do
    order_by(query, [p], asc: coalesce(p.published_at, p.inserted_at), asc: p.id)
  end

  defp apply_global_order(query, _newest) do
    order_by(query, [p], desc: coalesce(p.published_at, p.inserted_at), desc: p.id)
  end

  # The cursor has to compare the same tuple the order uses. `apply_cursor_filters`
  # compares last_activity_at, so on this feed a boundary post with a recent reply
  # restarted the page, and an unseen post with one was skipped.
  defp apply_global_cursor_filters(query, opts) do
    query
    |> global_cursor(Keyword.get(opts, :max_id), :older)
    |> global_cursor(Keyword.get(opts, :min_id), :newer)
    |> global_cursor(Keyword.get(opts, :since_id), :newer)
  end

  defp global_cursor(query, nil, _direction), do: query

  defp global_cursor(query, id, direction) do
    case lookup_post_time_cursor(id) do
      nil -> query
      boundary -> where_past_global_boundary(query, boundary, direction)
    end
  end

  defp where_past_global_boundary(query, {at, id}, :older) do
    where(
      query,
      [p],
      fragment(
        "(COALESCE(?, ?), ?) < (?, ?)",
        p.published_at,
        p.inserted_at,
        p.id,
        ^at,
        type(^id, Ecto.UUID)
      )
    )
  end

  defp where_past_global_boundary(query, {at, id}, :newer) do
    where(
      query,
      [p],
      fragment(
        "(COALESCE(?, ?), ?) > (?, ?)",
        p.published_at,
        p.inserted_at,
        p.id,
        ^at,
        type(^id, Ecto.UUID)
      )
    )
  end

  defp lookup_post_time_cursor(id) when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id) do
      Repo.one(
        from p in Post,
          where: p.id == ^uuid,
          select: {coalesce(p.published_at, p.inserted_at), p.id}
      )
    else
      _ -> nil
    end
  end

  defp lookup_post_time_cursor(_), do: nil

  # ---------------------------------------------------------------------------
  # Group Timeline
  # ---------------------------------------------------------------------------

  @doc """
  Returns the group timeline: posts with the given group_id in reverse
  chronological order with cursor-based pagination.

  For private groups, verifies that the viewer is an approved member.
  Public groups show all posts to everyone.

  ## Options
    * `:limit`    - max number of posts (default 20, max 40)
    * `:max_id`   - return posts older than this id
    * `:min_id`   - return posts newer than this id
    * `:since_id` - return posts newer than this id
  """
  def group_timeline(group_id, viewer_id, opts \\ []) do
    case Hybridsocial.Groups.get_group(group_id) do
      nil ->
        {:error, :not_found}

      group ->
        if group.visibility != :public && !Hybridsocial.Groups.member?(group_id, viewer_id) do
          {:error, :forbidden}
        else
          limit = parse_limit(opts)

          query =
            Post
            |> where([p], p.group_id == ^group_id)
            |> where([p], is_nil(p.deleted_at))
            |> exclude_unpublished()
            |> Visibility.apply_suspension_filter()
            |> apply_cursor_filters(opts)
            # Pinned posts surface at the top of the group timeline.
            # `desc: is_pinned` (boolean) puts true ahead of false; the
            # newest-first secondary sort kicks in within each group.
            |> order_by([p], desc: p.is_pinned, desc: p.inserted_at)
            |> limit(^limit)
            |> preload([:identity, :quote])

          {:ok, Repo.all(query)}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp parse_limit(opts) do
    opts
    |> Keyword.get(:limit, @default_limit)
    |> min(@max_limit)
    |> max(1)
  end

  # Cursor filters used by public_timeline / hashtag_timeline /
  # account_timeline / list_timeline. The visible ORDER BY for those
  # feeds is `coalesce(last_activity_at, published_at, inserted_at)
  # DESC, id DESC`, so the cursor must compare against the same
  # expression — UUIDs aren't time-ordered, so the previous
  # `p.id < max_id` skipped or repeated rows arbitrarily and posts
  # whose UUID happened to sort lex-after the boundary just never
  # appeared.
  defp apply_cursor_filters(query, opts) do
    query
    |> maybe_max_id(Keyword.get(opts, :max_id))
    |> maybe_min_id(Keyword.get(opts, :min_id))
    |> maybe_since_id(Keyword.get(opts, :since_id))
  end

  defp maybe_max_id(query, nil), do: query

  defp maybe_max_id(query, max_id) do
    case lookup_activity_cursor(max_id) do
      nil ->
        query

      {ia, pid} ->
        where(
          query,
          [p],
          fragment(
            "(COALESCE(?, COALESCE(?, ?)), ?) < (?, ?)",
            p.last_activity_at,
            p.published_at,
            p.inserted_at,
            p.id,
            ^ia,
            type(^pid, Ecto.UUID)
          )
        )
    end
  end

  defp maybe_min_id(query, nil), do: query

  defp maybe_min_id(query, min_id) do
    case lookup_activity_cursor(min_id) do
      nil ->
        query

      {ia, pid} ->
        where(
          query,
          [p],
          fragment(
            "(COALESCE(?, COALESCE(?, ?)), ?) > (?, ?)",
            p.last_activity_at,
            p.published_at,
            p.inserted_at,
            p.id,
            ^ia,
            type(^pid, Ecto.UUID)
          )
        )
    end
  end

  defp maybe_since_id(query, nil), do: query

  defp maybe_since_id(query, since_id) do
    case lookup_activity_cursor(since_id) do
      nil ->
        query

      {ia, pid} ->
        where(
          query,
          [p],
          fragment(
            "(COALESCE(?, COALESCE(?, ?)), ?) > (?, ?)",
            p.last_activity_at,
            p.published_at,
            p.inserted_at,
            p.id,
            ^ia,
            type(^pid, Ecto.UUID)
          )
        )
    end
  end

  # Resolve the boundary post id into the same coalesced timestamp
  # used in the ORDER BY. Falls back to nil when the cursor doesn't
  # match any row, in which case the caller falls through to no-cursor
  # behaviour (latest page) instead of returning empty.
  defp lookup_activity_cursor(id) when is_binary(id) do
    Repo.one(
      from p in Post,
        where: p.id == ^id,
        select:
          {fragment(
             "COALESCE(?, COALESCE(?, ?))",
             p.last_activity_at,
             p.published_at,
             p.inserted_at
           ), p.id}
    )
  end

  defp lookup_activity_cursor(_), do: nil

  defp apply_boost_cursor_filters(query, opts) do
    query
    |> maybe_boost_max_id(Keyword.get(opts, :max_id))
    |> maybe_boost_min_id(Keyword.get(opts, :min_id))
  end

  defp maybe_boost_max_id(query, nil), do: query
  defp maybe_boost_max_id(query, max_id), do: where(query, [b], b.id < ^max_id)

  defp maybe_boost_min_id(query, nil), do: query
  defp maybe_boost_min_id(query, min_id), do: where(query, [b], b.id > ^min_id)

  defp maybe_exclude_replies(query, true = _include), do: query

  # Orphan federated replies are a common source of "why is a reply
  # showing up on Explore as if it's a top-level post?" — they arrive
  # from federation with `parent_ap_id` set, but we never managed to
  # link `parent_id` (parent lives on a third instance, or the reply
  # beat the parent to us). Treat those as replies too. A bumped root
  # already surfaces the thread, so hiding these loses no signal.
  defp maybe_exclude_replies(query, false = _include) do
    where(query, [p], is_nil(p.parent_id) and is_nil(p.parent_ap_id))
  end

  defp maybe_only_media(query, false), do: query
  defp maybe_only_media(query, true), do: where(query, [p], p.post_type == "media")

  defp maybe_only_pinned(query, false), do: query

  # Profile pin filter: a post pinned in a group / on a page also has
  # `is_pinned = true`, but it lives in that scope's timeline, not on
  # the author's profile. Excluding `group_id`/`page_id` here keeps
  # group/page pins from leaking onto the author's profile pinned
  # row.
  defp maybe_only_pinned(query, true) do
    where(query, [p], p.is_pinned == true and is_nil(p.group_id) and is_nil(p.page_id))
  end

  defp apply_account_visibility(query, identity_id, viewer_id)
       when identity_id == viewer_id and not is_nil(viewer_id) do
    # Owner sees everything
    query
  end

  defp apply_account_visibility(query, identity_id, viewer_id) when not is_nil(viewer_id) do
    # Check if viewer follows the account
    follows? =
      Follow
      |> where(
        [f],
        f.follower_id == ^viewer_id and
          f.followee_id == ^identity_id and
          f.status == :accepted
      )
      |> Repo.exists?()

    if follows? do
      where(query, [p], p.visibility in ["public", "followers"])
    else
      where(query, [p], p.visibility == "public")
    end
  end

  defp apply_account_visibility(query, _identity_id, nil) do
    where(query, [p], p.visibility == "public")
  end

  defp blocked_by?(account_id, viewer_id) do
    Block
    |> where([b], b.blocker_id == ^account_id and b.blocked_id == ^viewer_id)
    |> Repo.exists?()
  end

  # Cache is only used for first-page loads (no cursor params).
  defp cacheable?(opts) do
    is_nil(Keyword.get(opts, :max_id)) and
      is_nil(Keyword.get(opts, :min_id)) and
      is_nil(Keyword.get(opts, :since_id))
  end

  defp safe_cache_get(fun) do
    try do
      fun.()
    rescue
      _ -> nil
    end
  end

  defp safe_cache_set(fun) do
    try do
      fun.()
    rescue
      _ -> :ok
    end
  end

  @doc """
  Merges posts and boosts into a single timeline, sorted by timestamp descending.

  Returns a list of maps with `:type` (`:post` or `:boost`), `:data`, and
  `:timestamp` keys. Used by timeline algorithm implementations to combine
  different entry types into a unified feed.
  """
  def merge_timeline_entries(posts, boosts) do
    post_entries = Enum.map(posts, fn p -> %{type: :post, data: p, timestamp: p.inserted_at} end)

    boost_entries =
      Enum.map(boosts, fn b -> %{type: :boost, data: b, timestamp: b.inserted_at} end)

    (post_entries ++ boost_entries)
    |> Enum.sort_by(& &1.timestamp, {:desc, DateTime})
  end
end
