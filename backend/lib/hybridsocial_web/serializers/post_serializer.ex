defmodule HybridsocialWeb.Serializers.PostSerializer do
  @moduledoc """
  Shared post serialization for API responses.
  Enriches posts with user-specific state, reactions breakdown,
  link previews, mentions, tags, and custom emoji.
  """

  import Ecto.Query

  alias Hybridsocial.Repo
  alias Hybridsocial.Social.{Reaction, Boost, Bookmark, PostMute, Poll, PollOption, PollVote}
  alias Hybridsocial.Social.QuoteVisibility
  alias Hybridsocial.Media.MediaFile
  alias Hybridsocial.Content.{LinkPreviews, CustomEmoji}

  # A quote inside a quote still shows; a third level doesn't. Posts often quote
  # a quote that owns the actual media, and would show an empty card without it.
  @quote_depth 2

  @doc """
  Serializes a single post. Pass current_identity_id to include
  user-specific state (boosted, bookmarked, muted, current_reaction).
  """
  def serialize(post, opts \\ [])

  def serialize(%{deleted_at: deleted_at} = post, _opts) when not is_nil(deleted_at) do
    serialize_tombstone(post.id)
  end

  def serialize(post, opts) do
    [serialized] = serialize_many([post], opts)
    serialized
  end

  @doc """
  Serializes a list of posts. Everything is looked up for the whole list at
  once, quotes included, so the number of queries doesn't grow with its length.
  """
  def serialize_many(posts, opts \\ [])

  def serialize_many([], _opts), do: []

  def serialize_many(posts, opts) do
    posts = Repo.preload(posts, [:identity, quote: [:identity, quote: :identity]])
    data = load(posts, Keyword.get(opts, :current_identity_id))
    Enum.map(posts, &render(&1, data, @quote_depth))
  end

  @doc """
  Serializes the mix of posts and boosts that Home and the profile show. Each
  entry is `%{type: :post | :boost, data: struct}`.

  A boost becomes `type: "boost"`, with the booster as `account` and the
  boosted post as `post`.
  """
  def serialize_entries(entries, opts \\ []) do
    boosts = for %{type: :boost, data: boost} <- entries, do: boost

    posts =
      for %{type: type, data: data} <- entries do
        if type == :boost, do: data.post, else: data
      end

    serialized =
      posts
      |> Enum.filter(&is_nil(&1.deleted_at))
      |> Enum.uniq_by(& &1.id)
      |> serialize_many(opts)
      |> Map.new(&{&1.id, &1})

    badges = Hybridsocial.Badges.instance_badges_many(Enum.map(boosts, & &1.identity))
    post = fn id -> Map.get_lazy(serialized, id, fn -> serialize_tombstone(id) end) end

    Enum.map(entries, fn
      %{type: :post, data: data} ->
        post.(data.id)

      %{type: :boost, data: boost} ->
        %{
          id: boost.id,
          type: "boost",
          created_at: boost.inserted_at,
          account: serialize_account(boost.identity, badges[boost.identity_id]),
          post: post.(boost.post.id)
        }
    end)
  end

  # Every lookup that `render/3` needs, for these posts and the quotes they show.
  defp load(posts, viewer_id) do
    is_staff? = viewer_id && Hybridsocial.Auth.RBAC.staff?(viewer_id)
    quotes = quotes_in(posts)
    readable = QuoteVisibility.readable_ids(quotes, viewer_id, is_staff?)

    shown =
      Enum.uniq_by(posts ++ Enum.filter(quotes, &MapSet.member?(readable, &1.id)), & &1.id)

    ids = Enum.map(shown, & &1.id)
    media = batch_media_attachments(ids)
    with_media = Map.keys(media)

    %{
      viewer_id: viewer_id,
      is_staff?: is_staff?,
      readable_quotes: readable,
      user_state:
        if(viewer_id, do: batch_user_state(ids, viewer_id), else: batch_user_state([], nil)),
      reactions: batch_reactions(ids, viewer_id),
      media: media,
      media_replies: batch_media_reply_counts(with_media),
      media_reactions: batch_media_reaction_counts(with_media),
      target_media: batch_target_media_summaries(shown),
      thread_counts: batch_thread_reply_counts(shown),
      badges: Hybridsocial.Badges.badges_for_posts(shown),
      cards: batch_cards(shown),
      tags: batch_tags(ids),
      emojis: batch_emojis(shown),
      parent_authors: batch_parent_authors(shown),
      polls: batch_polls(for(%{post_type: "poll", id: id} <- shown, do: id), viewer_id),
      groups: batch_groups(shown),
      pages: batch_pages(shown, viewer_id)
    }
  end

  # Both levels. A loaded quote can be nil, or the association not loaded.
  defp quotes_in(posts) do
    first_level = loaded_quotes(posts)
    first_level ++ loaded_quotes(first_level)
  end

  defp loaded_quotes(posts) do
    for %{quote: %Hybridsocial.Social.Post{} = quoted} <- posts, do: quoted
  end

  defp render(post, data, depth) do
    {boosts, bookmarks, mutes, my_reactions} = data.user_state
    {quote_post, quote_unavailable} = render_quote(post, data, depth)
    target_media = data.target_media[post.id]
    base_url = HybridsocialWeb.Endpoint.url()

    %{
      id: post.id,
      type: post.post_type,
      uri: post.ap_id || "#{base_url}/posts/#{post.id}",
      url: "#{base_url}/post/#{post.id}",
      content: post.content,
      content_html: post.content_html,
      visibility: post.visibility,
      sensitive: match?(%{force_sensitive: true}, post.identity) or post.sensitive,
      spoiler_text: post.spoiler_text,
      language: post.language,
      reply_count: post.reply_count,
      thread_reply_count: thread_count_for(post, data.thread_counts),
      boost_count: post.boost_count,
      reaction_count: post.reaction_count,
      is_pinned: post.is_pinned,
      # Which scope the pin actually applies to. Lets the client hide
      # the "Pinned" badge / Unpin action on feeds outside that scope,
      # so a group-pin doesn't read as a profile-pin when the same
      # post shows up on the author's parent profile timeline.
      pin_scope: pin_scope_name(post),
      is_boosted: MapSet.member?(boosts, post.id),
      is_bookmarked: MapSet.member?(bookmarks, post.id),
      is_muted: MapSet.member?(mutes, post.id),
      current_user_reaction: Map.get(my_reactions, post.id),
      created_at: post.inserted_at,
      # Feeds order by `last_activity_at` (a reply bumps every ancestor),
      # so without it the client can't explain why an old post resurfaced.
      last_activity_at: post.last_activity_at,
      edited_at: post.edited_at,
      edit_expires_at: Map.get(post, :edit_expires_at),
      # When the post deletes itself (#261 timer or #254 account auto-delete).
      expires_at: expires_at(post),
      account: serialize_account(post.identity, data.badges[post.id]),
      parent_id: post.parent_id,
      root_id: post.root_id,
      # For a reply to one image: which one (1-based), and its preview.
      target_media_id: Map.get(post, :target_media_id),
      target_media_index: target_media && target_media.index,
      target_media_preview_url: target_media && target_media.preview_url,
      media_reply_counts: Map.get(data.media_replies, post.id, %{}),
      media_reaction_counts: Map.get(data.media_reactions, post.id, %{}),
      in_reply_to_account_id: data.parent_authors[post.parent_id],
      quote: quote_post,
      quote_unavailable: quote_unavailable,
      card: data.cards[post.id],
      mentions: extract_mentions(post.content_html || post.content || ""),
      tags: Map.get(data.tags, post.id, []),
      emojis: emojis_for_post(post, data.emojis),
      reactions: Map.get(data.reactions, post.id, []),
      media_attachments: Map.get(data.media, post.id, []),
      poll: data.polls[post.id],
      group: data.groups[post.group_id],
      page: data.pages[post.page_id]
    }
    |> maybe_put_staff_fields(post, data.is_staff?)
  end

  # `{serialized quote or nil, whether one exists that this viewer can't see}`.
  defp render_quote(%{quote: %Hybridsocial.Social.Post{} = quoted}, data, depth)
       when depth > 0 do
    cond do
      not MapSet.member?(data.readable_quotes, quoted.id) -> {nil, true}
      quoted.deleted_at -> {serialize_tombstone(quoted.id), false}
      true -> {render(quoted, data, depth - 1), false}
    end
  end

  defp render_quote(_post, _data, _depth), do: {nil, false}

  # Staff-only fields: things that leak moderation signal to regular
  # users (pending-report counts, admin-hidden, reply-lock) are only
  # included when the viewer has staff. Defaults apply on the client
  # side for everyone else.
  defp maybe_put_staff_fields(payload, _post, false), do: payload
  defp maybe_put_staff_fields(payload, _post, nil), do: payload

  defp maybe_put_staff_fields(payload, post, _is_staff) do
    Map.merge(payload, %{
      open_report_count: post.open_report_count || 0,
      hidden_at: Map.get(post, :hidden_at),
      replies_locked_at: Map.get(post, :replies_locked_at)
    })
  end

  @doc """
  Layer a viewer's interaction state onto an already-serialized list of
  posts that was produced anonymously (`current_identity_id: nil`).

  This exists so a prewarmed, viewer-independent feed snapshot (see
  `Hybridsocial.Feeds.Snapshot`) can be reused for a logged-in viewer
  without re-running the expensive content serialization — only the cheap
  per-viewer lookups run here.

  The input is the cache-round-tripped snapshot, so every map is
  string-keyed; the patched fields are written with string keys to match.

  IMPORTANT: the set of fields patched here must stay in sync with the
  viewer-dependent fields in `serialize_many/2`: `is_boosted`,
  `is_bookmarked`, `is_muted`, `current_user_reaction`, the per-reaction
  `me` flag, poll `voted` / `own_votes`, and `page.can_edit`. Staff-only
  moderation fields are intentionally NOT added — the prewarmed first page
  omits them.
  """
  def apply_viewer_state(serialized, nil), do: serialized
  def apply_viewer_state([], _viewer_id), do: []

  def apply_viewer_state(serialized, viewer_id) do
    post_ids = Enum.map(serialized, & &1["id"])
    {boosts, bookmarks, mutes, reactions_map} = batch_user_state(post_ids, viewer_id)

    my_reactions =
      Reaction
      |> where([r], r.post_id in ^post_ids and r.identity_id == ^viewer_id)
      |> select([r], {r.post_id, r.type})
      |> Repo.all()
      |> MapSet.new()

    polls = batch_polls(for(%{"type" => "poll", "id" => id} <- serialized, do: id), viewer_id)
    editable_pages = batch_editable_pages(serialized, viewer_id)
    hidden_authors = QuoteVisibility.hidden_by_viewer(quote_author_ids(serialized), viewer_id)

    Enum.map(serialized, fn post ->
      id = post["id"]

      post
      |> hide_quotes_from(hidden_authors)
      |> Map.put("is_boosted", MapSet.member?(boosts, id))
      |> Map.put("is_bookmarked", MapSet.member?(bookmarks, id))
      |> Map.put("is_muted", MapSet.member?(mutes, id))
      |> Map.put("current_user_reaction", Map.get(reactions_map, id))
      |> patch_reactions_me(id, my_reactions)
      |> patch_poll_votes(id, polls)
      |> patch_page_can_edit(editable_pages)
    end)
  end

  # The anonymous snapshot only shows quotes fit for anyone, but it can't know who
  # this viewer has blocked or muted, so those come out here. Both quote levels.
  defp quote_author_ids(serialized) do
    serialized
    |> Enum.flat_map(fn post ->
      first = post["quote"] || %{}
      second = first["quote"] || %{}
      [get_in(first, ["account", "id"]), get_in(second, ["account", "id"])]
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp hide_quotes_from(%{"quote" => %{} = quoted} = post, hidden_authors) do
    if MapSet.member?(hidden_authors, get_in(quoted, ["account", "id"])) do
      post |> Map.put("quote", nil) |> Map.put("quote_unavailable", true)
    else
      Map.put(post, "quote", hide_quotes_from(quoted, hidden_authors))
    end
  end

  defp hide_quotes_from(post, _hidden_authors), do: post

  # `page.can_edit` is viewer-dependent — whether THIS viewer may edit/delete a
  # post authored as a page. The anonymous snapshot bakes it `false`; recompute
  # it for the real viewer so a page's managers still see Edit/Delete on their
  # own page's posts on a prewarmed public timeline.
  #
  # Resolved in bulk like every other field here: the distinct page ids across
  # the batch go to `Pages.editable_page_ids/2` in two queries, rather than
  # `Pages.can_edit?/2` (up to three queries) per post. A page authoring several
  # posts on one timeline is the common case and is now checked once.
  defp batch_editable_pages(serialized, viewer_id) do
    serialized
    |> Enum.flat_map(fn
      %{"page" => %{"id" => page_id}} when is_binary(page_id) -> [page_id]
      _ -> []
    end)
    |> Hybridsocial.Pages.editable_page_ids(viewer_id)
  end

  defp patch_page_can_edit(%{"page" => %{"id" => page_id} = page} = post, editable_pages)
       when is_binary(page_id) do
    Map.put(post, "page", Map.put(page, "can_edit", MapSet.member?(editable_pages, page_id)))
  end

  defp patch_page_can_edit(post, _editable_pages), do: post

  # Recompute only the per-viewer `me` flag on each reaction; the counts
  # in the snapshot are viewer-independent and stay as-is.
  defp patch_reactions_me(post, id, my_reactions) do
    case post["reactions"] do
      reactions when is_list(reactions) ->
        patched =
          Enum.map(reactions, fn r ->
            Map.put(r, "me", MapSet.member?(my_reactions, {id, r["name"]}))
          end)

        Map.put(post, "reactions", patched)

      _ ->
        post
    end
  end

  # Poll `voted` / `own_votes` are per-viewer, so polls are looked up again.
  defp patch_poll_votes(%{"type" => "poll"} = post, id, polls),
    do: Map.put(post, "poll", polls[id])

  defp patch_poll_votes(post, _id, _polls), do: post

  # The earlier of the post's own timer (#261) and the author's account-wide
  # auto-delete (#254), mirroring `AutoDeleteWorker`: only posts published
  # after the setting was switched on are eligible.
  defp expires_at(post) do
    [Map.get(post, :expires_at), auto_delete_at(post)]
    |> Enum.reject(&is_nil/1)
    |> Enum.min(DateTime, fn -> nil end)
  end

  defp auto_delete_at(%{
         published_at: %DateTime{} = published_at,
         identity: %Hybridsocial.Accounts.Identity{
           is_local: true,
           auto_delete_after_months: months,
           auto_delete_enabled_at: %DateTime{} = enabled_at
         }
       })
       when is_integer(months) do
    if DateTime.compare(published_at, enabled_at) != :lt,
      do: DateTime.shift(published_at, month: months)
  end

  defp auto_delete_at(_), do: nil

  @doc "Serialize a tombstone placeholder for unavailable posts."
  def serialize_tombstone(id) do
    %{
      id: id,
      type: "tombstone",
      content: nil,
      content_html: nil,
      tombstone: %{reason: "deleted"}
    }
  end

  # --- Account ---

  def serialize_account(nil, _badges), do: nil

  def serialize_account(%Hybridsocial.Accounts.Identity{} = identity, badges) do
    domain = extract_domain(identity)
    verification_tier = Map.get(identity, :verification_tier)

    %{
      id: identity.id,
      type: HybridsocialWeb.Helpers.Account.api_type(identity.type),
      handle: identity.handle,
      acct: HybridsocialWeb.Helpers.Account.build_acct(identity),
      display_name: identity.display_name,
      # Custom emojis so `:shortcode:` in a post author's display_name renders.
      emojis: HybridsocialWeb.Helpers.Account.remote_emojis(Map.get(identity, :emojis, []) || []),
      avatar_url: HybridsocialWeb.Helpers.Account.remote_image(identity.avatar_url),
      header_url:
        HybridsocialWeb.Helpers.Account.remote_image(Map.get(identity, :header_url, nil)),
      bio: Map.get(identity, :bio, nil),
      bio_html:
        if is_struct(identity, Hybridsocial.Accounts.Identity) do
          Hybridsocial.Accounts.bio_html(identity)
        else
          nil
        end,
      is_bot: Map.get(identity, :is_bot, false),
      is_locked: Map.get(identity, :is_locked, false),
      badges: badges,
      verification_tier: verification_tier,
      is_verified: Hybridsocial.Accounts.Identity.verified?(identity),
      domain: domain,
      # Was Map.get(identity, :url) — but Identity has no :url field, so this
      # was always nil. Use the profile_url helper (profile_url || ap_actor_url).
      url: HybridsocialWeb.Helpers.Account.profile_url(identity),
      created_at: identity.inserted_at
    }
  end

  def serialize_account(_, _), do: nil

  # --- Private helpers ---

  defp batch_user_state(post_ids, identity_id) when post_ids != [] do
    boosts =
      Boost
      |> where(
        [b],
        b.post_id in ^post_ids and b.identity_id == ^identity_id and is_nil(b.deleted_at)
      )
      |> select([b], b.post_id)
      |> Repo.all()
      |> MapSet.new()

    bookmarks =
      Bookmark
      |> where([b], b.post_id in ^post_ids and b.identity_id == ^identity_id)
      |> select([b], b.post_id)
      |> Repo.all()
      |> MapSet.new()

    mutes =
      PostMute
      |> where([m], m.post_id in ^post_ids and m.identity_id == ^identity_id)
      |> select([m], m.post_id)
      |> Repo.all()
      |> MapSet.new()

    reactions =
      Reaction
      |> where([r], r.post_id in ^post_ids and r.identity_id == ^identity_id)
      |> select([r], {r.post_id, r.type})
      |> Repo.all()
      |> Map.new()

    {boosts, bookmarks, mutes, reactions}
  end

  defp batch_user_state(_, _), do: {MapSet.new(), MapSet.new(), MapSet.new(), %{}}

  defp batch_reactions(post_ids, current_identity_id) when post_ids != [] do
    # Group reactions by post_id and type
    rows =
      Reaction
      |> where([r], r.post_id in ^post_ids)
      |> group_by([r], [r.post_id, r.type])
      |> select([r], {r.post_id, r.type, count(r.id)})
      |> Repo.all()

    # Get current user's reactions
    my_reactions =
      if current_identity_id do
        Reaction
        |> where([r], r.post_id in ^post_ids and r.identity_id == ^current_identity_id)
        |> select([r], {r.post_id, r.type})
        |> Repo.all()
        |> MapSet.new()
      else
        MapSet.new()
      end

    rows
    |> Enum.group_by(fn {post_id, _type, _count} -> post_id end)
    |> Map.new(fn {post_id, entries} ->
      reactions =
        Enum.map(entries, fn {_pid, type, count} ->
          %{name: type, count: count, me: MapSet.member?(my_reactions, {post_id, type})}
        end)

      {post_id, reactions}
    end)
  end

  defp batch_reactions(_, _), do: %{}

  # Polls, local or remote, in the Mastodon-style shape the frontend's `Poll`
  # type expects: `multiple` (not multiple_choice), `expired`, `options[].title`
  # (not `text`), and the viewer's `voted` and `own_votes` indices.
  defp batch_polls([], _viewer_id), do: %{}

  defp batch_polls(post_ids, viewer_id) do
    polls = Repo.all(from p in Poll, where: p.post_id in ^post_ids)
    poll_ids = Enum.map(polls, & &1.id)

    options =
      from(o in PollOption, where: o.poll_id in ^poll_ids, order_by: [asc: o.position])
      |> Repo.all()
      |> Enum.group_by(& &1.poll_id)

    own_votes =
      if viewer_id do
        from(v in PollVote,
          where: v.poll_id in ^poll_ids and v.identity_id == ^viewer_id,
          select: v.option_id
        )
        |> Repo.all()
        |> MapSet.new()
      else
        MapSet.new()
      end

    Map.new(polls, &{&1.post_id, render_poll(&1, Map.get(options, &1.id, []), own_votes)})
  end

  defp render_poll(poll, options, own_votes) do
    own_indices =
      for {option, index} <- Enum.with_index(options),
          MapSet.member?(own_votes, option.id),
          do: index

    %{
      id: poll.id,
      expires_at: poll.expires_at,
      expired: poll_expired?(poll.expires_at),
      multiple: poll.multiple_choice,
      votes_count: options |> Enum.map(&(&1.votes_count || 0)) |> Enum.sum(),
      voters_count: poll.voters_count,
      voted: own_indices != [],
      own_votes: own_indices,
      options: Enum.map(options, &%{title: &1.text, votes_count: &1.votes_count})
    }
  end

  defp poll_expired?(nil), do: false

  defp poll_expired?(%DateTime{} = expires_at) do
    DateTime.compare(DateTime.utc_now(), expires_at) == :gt
  end

  defp poll_expired?(%NaiveDateTime{} = expires_at) do
    case DateTime.from_naive(expires_at, "Etc/UTC") do
      {:ok, dt} -> DateTime.compare(DateTime.utc_now(), dt) == :gt
      _ -> false
    end
  end

  defp poll_expired?(_), do: false

  defp batch_cards(posts) do
    urls =
      for post <- posts,
          [url | _] <- [LinkPreviews.extract_urls(post.content || "")],
          into: %{},
          do: {post.id, url}

    previews = urls |> Map.values() |> LinkPreviews.cached_previews()

    for {post_id, url} <- urls, {:ok, preview} <- [previews[url]], into: %{} do
      {post_id,
       %{
         url: preview.url,
         title: preview.title,
         description: preview.description,
         # The card image is a third-party site's; proxy it like post media.
         image: HybridsocialWeb.Helpers.Account.remote_image(preview.image_url),
         provider_name: preview.site_name
       }}
    end
  end

  # --- Media attachments ---

  # `reply_count` counts direct replies only (it is Mastodon's
  # `replies_count`, and other clients rely on that), so a root post with two
  # comments and a dozen replies under them showed "2". `thread_reply_count`
  # is the whole conversation under a root post: every live reply whose
  # `root_id` is that post. Only roots get one (a reply's own figure stays its
  # direct `reply_count`), and only roots that have replies at all are
  # queried, so a feed page costs a single grouped count on the
  # `posts.root_id` index.
  defp thread_root?(post), do: is_nil(post.root_id) and (post.reply_count || 0) > 0

  defp thread_count_for(post, counts) do
    if thread_root?(post), do: Map.get(counts, post.id, post.reply_count), else: post.reply_count
  end

  defp batch_thread_reply_counts(posts) do
    root_ids = for post <- posts, thread_root?(post), do: post.id

    if root_ids == [] do
      %{}
    else
      from(p in Hybridsocial.Social.Post,
        where: p.root_id in ^root_ids and is_nil(p.deleted_at) and not is_nil(p.published_at),
        group_by: p.root_id,
        select: {p.root_id, count(p.id)}
      )
      |> Repo.all()
      |> Map.new()
    end
  end

  defp batch_media_attachments([]), do: %{}

  defp batch_media_attachments(post_ids) do
    MediaFile
    |> where([m], m.post_id in ^post_ids and is_nil(m.deleted_at))
    |> order_by([m], asc: m.inserted_at)
    |> Repo.all()
    |> Enum.group_by(& &1.post_id, &serialize_media_attachment/1)
  end

  # --- Per-image counts ---

  # `%{post_id => %{media_id => count}}` of the replies to one of a post's
  # images. A deleted image's replies lose their `target_media_id`.
  defp batch_media_reply_counts([]), do: %{}

  defp batch_media_reply_counts(post_ids) do
    from(p in Hybridsocial.Social.Post,
      where: p.parent_id in ^post_ids and not is_nil(p.target_media_id) and is_nil(p.deleted_at),
      group_by: [p.parent_id, p.target_media_id],
      select: {p.parent_id, p.target_media_id, count(p.id)}
    )
    |> counts_by_media()
  end

  # The same for reactions to one image.
  defp batch_media_reaction_counts([]), do: %{}

  defp batch_media_reaction_counts(post_ids) do
    from(r in Reaction,
      where: r.post_id in ^post_ids and not is_nil(r.target_media_id),
      group_by: [r.post_id, r.target_media_id],
      select: {r.post_id, r.target_media_id, count(r.id)}
    )
    |> counts_by_media()
  end

  defp counts_by_media(query) do
    query
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_post_id, media_id, count} -> {media_id, count} end)
    |> Map.new(fn {post_id, counts} -> {post_id, Map.new(counts)} end)
  end

  # Build a `%{post_id => %{index, preview_url}}` map for every post
  # in the batch that's pinned to a specific media on its parent.
  # One query loads media for all referenced parents; per-post we
  # find the media's position + preview URL in the gallery.
  defp batch_target_media_summaries(posts) do
    pairs =
      posts
      |> Enum.flat_map(fn p ->
        case {Map.get(p, :target_media_id), Map.get(p, :parent_id)} do
          {media_id, parent_id} when is_binary(media_id) and is_binary(parent_id) ->
            [{p.id, parent_id, media_id}]

          _ ->
            []
        end
      end)

    if pairs == [] do
      %{}
    else
      parent_ids = pairs |> Enum.map(fn {_pid, parent_id, _mid} -> parent_id end) |> Enum.uniq()

      medias_by_parent =
        MediaFile
        |> where([m], m.post_id in ^parent_ids and is_nil(m.deleted_at))
        |> order_by([m], asc: m.inserted_at)
        |> Repo.all()
        |> Enum.group_by(& &1.post_id)

      Enum.reduce(pairs, %{}, fn {pid, parent_id, media_id}, acc ->
        medias = Map.get(medias_by_parent, parent_id, [])

        case Enum.find_index(medias, &(&1.id == media_id)) do
          nil ->
            acc

          idx ->
            media = Enum.at(medias, idx)

            url =
              if is_binary(media.remote_url) do
                Hybridsocial.Media.MediaProxy.url(media.remote_url)
              else
                Hybridsocial.Media.media_url(media)
              end

            preview_url = thumbnail_url(media) || url

            Map.put(acc, pid, %{index: idx + 1, preview_url: preview_url})
        end
      end)
    end
  end

  def serialize_media_attachment(%MediaFile{} = media) do
    # Remote attachments live on the author's instance. We rewrite
    # the URL through our media proxy so the client never reveals
    # its IP / UA to the remote host. Local uploads keep their
    # direct media_url.
    {url, remote_url} =
      if is_binary(media.remote_url) do
        {Hybridsocial.Media.MediaProxy.url(media.remote_url), media.remote_url}
      else
        {Hybridsocial.Media.media_url(media), nil}
      end

    %{
      id: media.id,
      type: media_type_for(media.content_type),
      url: url,
      preview_url: thumbnail_url(media) || url,
      remote_url: remote_url,
      description: media.alt_text,
      blurhash: media.blurhash,
      meta: %{
        original: %{
          width: media.width,
          height: media.height,
          duration: media.duration,
          size: media.file_size,
          content_type: media.content_type
        }
      }
    }
  end

  defp media_type_for(content_type) when is_binary(content_type) do
    cond do
      String.starts_with?(content_type, "image/") -> "image"
      String.starts_with?(content_type, "video/") -> "video"
      String.starts_with?(content_type, "audio/") -> "audio"
      true -> "unknown"
    end
  end

  defp media_type_for(_), do: "unknown"

  defp thumbnail_url(%MediaFile{thumbnail_path: path}) when is_binary(path) and path != "" do
    Hybridsocial.Media.Storage.url(path)
  end

  defp thumbnail_url(_), do: nil

  defp extract_mentions(html) when is_binary(html) do
    # Extract @mentions from content — look for links with class="mention" or @handle patterns
    mention_regex = ~r/@([a-zA-Z0-9_]+(?:@[a-zA-Z0-9.\-]+)?)/

    Regex.scan(mention_regex, html)
    |> Enum.map(fn [_, acct] -> %{acct: acct} end)
    |> Enum.reject(&Hybridsocial.Social.EveryoneMention.reserved_handle?(&1.acct))
    |> Enum.uniq_by(& &1.acct)
  end

  defp extract_mentions(_), do: []

  # Compact group/page summary so a post rendered in a feed can show
  # a "from <Group>" / "from <Page>" chip without the client needing
  # an extra round trip.
  defp batch_groups(posts) do
    case ids_of(posts, :group_id) do
      [] ->
        %{}

      ids ->
        for g <- Repo.all(from g in Hybridsocial.Groups.Group, where: g.id in ^ids), into: %{} do
          {g.id,
           %{
             id: g.id,
             name: g.name,
             avatar_url: HybridsocialWeb.Helpers.Account.remote_image(g.avatar_url),
             visibility: g.visibility
           }}
        end
    end
  end

  # `can_edit` tells the client whether THIS viewer may edit/delete the
  # post (it's authored as the page, so the strict author == viewer
  # check the UI uses otherwise fails). Mirrors get_owned_post's page path.
  defp batch_pages(posts, viewer_id) do
    ids = ids_of(posts, :page_id)
    editable = Hybridsocial.Pages.editable_page_ids(ids, viewer_id)

    for page <- Hybridsocial.Pages.get_pages(ids), into: %{} do
      {page.id,
       %{
         id: page.id,
         name: page.display_name || page.handle,
         avatar_url: HybridsocialWeb.Helpers.Account.remote_image(page.avatar_url),
         can_edit: MapSet.member?(editable, page.id)
       }}
    end
  end

  defp batch_tags(post_ids) do
    base_url = HybridsocialWeb.Endpoint.url()

    from(ph in "post_hashtags",
      join: h in Hybridsocial.Social.Hashtag,
      on: h.id == ph.hashtag_id,
      where: ph.post_id in type(^post_ids, {:array, Ecto.UUID}),
      select: {type(ph.post_id, Ecto.UUID), h.name, h.display_name}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_post_id, name, display_name} ->
      # Display the first-seen casing if recorded, else fall back to
      # the lowercase canonical. URL stays canonical for routing.
      %{name: display_name || name, slug: name, url: "#{base_url}/tags/#{name}"}
    end)
  end

  # The enabled custom emojis named in any of the posts, by shortcode.
  defp batch_emojis(posts) do
    case posts |> Enum.flat_map(&shortcodes(&1.content)) |> Enum.uniq() do
      [] ->
        %{}

      shortcodes ->
        from(e in CustomEmoji, where: e.shortcode in ^shortcodes and e.enabled == true)
        |> Repo.all()
        |> Map.new(&{&1.shortcode, &1})
    end
  end

  defp shortcodes(content) do
    for [_, code] <- Regex.scan(~r/:([a-zA-Z0-9_]+):/, content || ""), uniq: true, do: code
  end

  defp emojis_in_content(content, emojis) do
    for code <- shortcodes(content), emoji = emojis[code] do
      %{
        shortcode: emoji.shortcode,
        url: emoji.image_url,
        static_url: emoji.image_url,
        category: emoji.category
      }
    end
  end

  defp batch_parent_authors(posts) do
    case ids_of(posts, :parent_id) do
      [] ->
        %{}

      ids ->
        from(p in Hybridsocial.Social.Post, where: p.id in ^ids, select: {p.id, p.identity_id})
        |> Repo.all()
        |> Map.new()
    end
  end

  defp ids_of(posts, field),
    do: posts |> Enum.map(&Map.get(&1, field)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

  defp extract_domain(identity) do
    url = Map.get(identity, :url, nil)

    if url do
      case URI.parse(url) do
        %URI{host: host} when is_binary(host) ->
          local_host = URI.parse(HybridsocialWeb.Endpoint.url()).host
          if host == local_host, do: nil, else: host

        _ ->
          nil
      end
    else
      nil
    end
  end

  # Mirrors `Posts.pin_scope/1` but returns the string the API client
  # wants so the frontend doesn't have to know the precedence rules
  # (group > page > profile).
  defp pin_scope_name(%{group_id: gid}) when is_binary(gid), do: "group"
  defp pin_scope_name(%{page_id: pid}) when is_binary(pid), do: "page"
  defp pin_scope_name(_), do: "profile"

  # Merge two emoji sources into one deduplicated list:
  #   1. `post.emojis` — the per-post manifest the federation inbox
  #      built from the AP `tag` Emoji entries. Authoritative for
  #      remote posts, since the remote instance is the one that
  #      knows what `:blobcatgooglywanted2:` looks like over there.
  #   2. The instance-wide `custom_emojis` table — matches by
  #      shortcode against the post text. Covers local posts that
  #      reference admin-curated emojis without a per-post manifest.
  #
  # The per-post manifest wins on shortcode conflicts so a federated
  # `:fire:` keeps its source-instance glyph instead of being replaced
  # by ours.
  defp emojis_for_post(post, emojis) do
    federated = serialize_post_emojis(Map.get(post, :emojis))
    local = emojis_in_content(post.content, emojis)

    seen = MapSet.new(Enum.map(federated, & &1.shortcode))

    local_unique =
      Enum.reject(local, fn e -> MapSet.member?(seen, e.shortcode) end)

    federated ++ local_unique
  end

  # Normalize whatever Ecto handed back for the row's `:emojis` array
  # column to a stable `[%{shortcode, url, static_url}]` shape.
  defp serialize_post_emojis(emojis) when is_list(emojis) do
    emojis
    |> Enum.map(fn entry ->
      shortcode = Map.get(entry, "shortcode") || Map.get(entry, :shortcode)
      url = Map.get(entry, "url") || Map.get(entry, :url)
      static_url = Map.get(entry, "static_url") || Map.get(entry, :static_url) || url

      # Remote emoji are served by their origin server; proxy them.
      if is_binary(shortcode) and is_binary(url) do
        %{
          shortcode: shortcode,
          url: HybridsocialWeb.Helpers.Account.remote_image(url),
          static_url: HybridsocialWeb.Helpers.Account.remote_image(static_url)
        }
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp serialize_post_emojis(_), do: []
end
