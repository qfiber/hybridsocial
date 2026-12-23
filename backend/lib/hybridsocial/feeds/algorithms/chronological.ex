defmodule Hybridsocial.Feeds.Algorithms.Chronological do
  @moduledoc """
  Chronological timeline algorithm.

  Returns posts from followed accounts and own posts in strict reverse-chronological
  order, merged with boosts from followed accounts. This is the default algorithm
  and does not apply any scoring or ranking.
  """
  @behaviour Hybridsocial.Feeds.TimelineAlgorithm

  import Ecto.Query

  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Config
  alias Hybridsocial.Repo
  alias Hybridsocial.Social.{Post, Follow, Boost, FollowedTag}
  alias Hybridsocial.Feeds.Visibility
  alias Hybridsocial.Feeds

  @default_limit 20
  @max_limit 40

  @impl true
  def name, do: "chronological"

  @impl true
  def score_post(_post, _context), do: 0.0

  @impl true
  def home_feed(identity_id, opts) do
    limit = parse_limit(opts)
    # Resolve the cursor *once* from the cursor's post id. Both the
    # post and the boost queries paginate against the same instant,
    # so a single lookup keeps the page coherent.
    cursor = resolve_cursor(opts)

    # Subquery: IDs of accounts the viewer follows
    followed_ids =
      Follow
      |> where([f], f.follower_id == ^identity_id and f.status == :accepted)
      |> select([f], f.followee_id)

    # Followed hashtag IDs
    followed_tag_ids =
      FollowedTag
      |> where([ft], ft.identity_id == ^identity_id)
      |> where(
        [ft],
        ft.hashtag_id not in subquery(
          from(h in Hybridsocial.Social.Hashtag,
            where: h.name in subquery(Hybridsocial.Moderation.hidden_hashtag_names()),
            select: h.id
          )
        )
      )
      |> select([ft], ft.hashtag_id)

    # Post IDs from followed hashtags
    tagged_post_ids =
      from(ph in "post_hashtags",
        where: ph.hashtag_id in subquery(followed_tag_ids),
        select: ph.post_id
      )

    # Original posts from followed accounts + own posts + followed tags.
    # `apply_post_visibility` is the per-post audience gate: it keeps
    # public/unlisted plus followers-only when the viewer follows the
    # author, plus direct/list/group when the viewer is a recipient
    # / member, plus the viewer's own posts at any visibility. Without
    # this, a followed user's direct DMs to a third party would leak
    # into every follower's home feed.
    posts_query =
      Post
      |> where(
        [p],
        p.identity_id in subquery(followed_ids) or
          p.identity_id == ^identity_id or
          p.id in subquery(tagged_post_ids)
      )
      |> where([p], is_nil(p.deleted_at))
      |> where([p], not is_nil(p.published_at))
      |> where([p], is_nil(p.parent_id))
      |> apply_post_cursor(cursor)
      |> Visibility.apply_post_visibility(identity_id)
      |> Visibility.apply_block_filter(identity_id)
      |> Visibility.apply_mute_filter(identity_id)
      |> Visibility.apply_shadow_ban_filter(identity_id)
      |> Visibility.apply_suspension_filter()
      # `id DESC` is the explicit tie-breaker for posts inserted in
      # the same instant; without it the row-tuple cursor below
      # couldn't deterministically pick a "next page" boundary.
      |> order_by([p], desc: p.inserted_at, desc: p.id)
      |> limit(^limit)
      |> preload([:identity, :quote])
      |> Repo.all()

    # One list and not an `or`, which couldn't use the index.
    boosters =
      union_all(followed_ids, ^from(i in Identity, where: i.id == ^identity_id, select: i.id))

    # Boosts from followed accounts
    boosts_query =
      Boost
      |> where([b], b.identity_id in subquery(boosters))
      |> where([b], is_nil(b.deleted_at))
      |> join(:inner, [b], p in Post,
        as: :boosted,
        on: b.post_id == p.id and is_nil(p.deleted_at)
      )
      |> Visibility.apply_boost_suspension_filter()
      |> Visibility.apply_boost_viewer_filter(identity_id)
      |> apply_boost_cursor(cursor)
      |> no_older_than(posts_query, limit)
      |> order_by([b], desc: b.inserted_at, desc: b.id)
      |> limit(^limit)
      |> preload([b, p], post: {p, [:identity, :quote]})
      |> preload(:identity)

    boosts =
      boosts_query
      |> without_repeats(limit, &repeats(&1, identity_id, boosters, followed_tag_ids), limit)

    # Merge posts and boosts, sort by inserted_at descending, take limit
    Feeds.merge_timeline_entries(posts_query, boosts)
    |> Enum.take(limit)
  end

  # --- Private helpers ---

  # With a full page of posts, boosts older than its last one can't be on the page.
  defp no_older_than(query, posts, limit) do
    if length(posts) < limit,
      do: query,
      else: where(query, [b], b.inserted_at >= ^List.last(posts).inserted_at)
  end

  # Like Mastodon, a boost of a post that Home already shows, itself or by an
  # earlier boost, is left out. A page that comes up short is filled with older
  # boosts. As conditions on the boosts query, `repeats/4` made PostgreSQL read
  # every post by the accounts followed.
  defp without_repeats(query, limit, repeats, wanted) do
    page = Repo.all(query)
    hidden = page |> Enum.map(& &1.id) |> repeats.()
    shown = Enum.reject(page, &(&1.id in hidden))

    if length(page) < limit or length(shown) >= wanted do
      Enum.take(shown, wanted)
    else
      last = List.last(page)
      older = apply_boost_cursor(query, {:older, last.inserted_at, last.id})
      shown ++ without_repeats(older, limit, repeats, wanted - length(shown))
    end
  end

  # Which of these boosts are repeats. Asked of the database and not of the page,
  # so that it holds across pages.
  #
  # shortcut: an earlier boost counts even when it was hidden as a repeat itself,
  # so a post boosted without a break stays at its first place.
  defp repeats(boost_ids, identity_id, boosters, followed_tag_ids) do
    hours = Config.get("home_boost_repeat_hours", 24)

    itself =
      from(s in Post,
        where: s.id == parent_as(:boost).post_id and is_nil(s.parent_id),
        where: s.inserted_at > datetime_add(parent_as(:boost).inserted_at, ^(-hours), "hour")
      )

    by_author = where(itself, [s], s.identity_id in subquery(boosters))

    by_tag =
      from(s in itself,
        join: ph in "post_hashtags",
        on: ph.post_id == s.id,
        where: ph.hashtag_id in subquery(followed_tag_ids)
      )

    earlier =
      from(e in Boost,
        as: :earlier,
        where: e.post_id == parent_as(:boost).post_id and is_nil(e.deleted_at),
        where: e.identity_id in subquery(boosters),
        where: e.inserted_at < parent_as(:boost).inserted_at,
        where: e.inserted_at > datetime_add(parent_as(:boost).inserted_at, ^(-hours), "hour")
      )
      |> Visibility.apply_suspension_filter()
      |> Visibility.apply_mute_filter(identity_id)
      |> Visibility.apply_boost_mute_filter(identity_id)

    Repo.all(
      from b in Boost,
        as: :boost,
        where: b.id in ^boost_ids,
        where: exists(by_author) or exists(by_tag) or exists(earlier),
        select: b.id
    )
  end

  defp parse_limit(opts) do
    opts
    |> Keyword.get(:limit, @default_limit)
    |> min(@max_limit)
    |> max(1)
  end

  # Resolve the client's cursor (max_id / min_id / since_id), the id of a feed
  # entry, so a post's or a boost's, into a boundary {direction, inserted_at, id}
  # that both queries share.
  #
  # Returns nil when no cursor was sent OR it doesn't resolve (stale client), so
  # both fall back to the latest page rather than an empty one.
  defp resolve_cursor(opts) do
    cond do
      max_id = Keyword.get(opts, :max_id) ->
        case lookup_cursor(max_id),
          do: (
            nil -> nil
            {ia, id} -> {:older, ia, id}
          )

      min_id = Keyword.get(opts, :min_id) ->
        case lookup_cursor(min_id),
          do: (
            nil -> nil
            {ia, id} -> {:newer, ia, id}
          )

      since_id = Keyword.get(opts, :since_id) ->
        case lookup_cursor(since_id),
          do: (
            nil -> nil
            {ia, id} -> {:newer, ia, id}
          )

      true ->
        nil
    end
  end

  defp lookup_cursor(id) when is_binary(id) do
    Repo.one(from p in Post, where: p.id == ^id, select: {p.inserted_at, p.id}) ||
      Repo.one(from b in Boost, where: b.id == ^id, select: {b.inserted_at, b.id})
  end

  defp lookup_cursor(_), do: nil

  defp apply_post_cursor(query, nil), do: query

  defp apply_post_cursor(query, {:older, ia, id}) do
    where(query, [p], fragment("(?, ?) < (?, ?)", p.inserted_at, p.id, ^ia, type(^id, Ecto.UUID)))
  end

  defp apply_post_cursor(query, {:newer, ia, id}) do
    where(query, [p], fragment("(?, ?) > (?, ?)", p.inserted_at, p.id, ^ia, type(^id, Ecto.UUID)))
  end

  defp apply_boost_cursor(query, nil), do: query

  defp apply_boost_cursor(query, {:older, ia, id}) do
    where(query, [b], fragment("(?, ?) < (?, ?)", b.inserted_at, b.id, ^ia, type(^id, Ecto.UUID)))
  end

  defp apply_boost_cursor(query, {:newer, ia, id}) do
    where(query, [b], fragment("(?, ?) > (?, ?)", b.inserted_at, b.id, ^ia, type(^id, Ecto.UUID)))
  end
end
