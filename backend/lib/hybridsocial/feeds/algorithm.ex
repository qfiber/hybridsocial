defmodule Hybridsocial.Feeds.Algorithm do
  @moduledoc """
  Algorithmic feed ("For You") implementation.
  Provides ranked feed based on interaction affinity, engagement velocity,
  content affinity, and freshness.
  """
  import Ecto.Query

  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.{Cache, Repo}
  alias Hybridsocial.Feeds.{Signals, Visibility}
  alias Hybridsocial.Social.{Post, Follow, Reaction, Boost}

  @default_limit 20
  @max_limit 40
  # Candidate window: last 48 hours
  @candidate_window_hours 48
  # From followed accounts, from popular posts, and in the final order.
  @max_candidates 500
  # How long someone can keep scrolling in one order.
  @ranking_ttl 3600

  @doc """
  Upserts an interaction signal between two identities.
  Increments the interaction count and updates the last_interaction timestamp.
  Optionally merges content tags.
  """
  def record_interaction(identity_id, target_identity_id, tags \\ []) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    existing =
      Signals
      |> where([s], s.identity_id == ^identity_id and s.target_identity_id == ^target_identity_id)
      |> Repo.one()

    case existing do
      nil ->
        tag_map = tags_to_map(tags)

        %Signals{}
        |> Signals.changeset(%{
          identity_id: identity_id,
          target_identity_id: target_identity_id,
          interaction_count: 1,
          last_interaction: now,
          content_tags: tag_map
        })
        |> Repo.insert()

      signal ->
        merged_tags = merge_tags(signal.content_tags || %{}, tags)

        signal
        |> Signals.changeset(%{
          interaction_count: signal.interaction_count + 1,
          last_interaction: now,
          content_tags: merged_tags
        })
        |> Repo.update()
    end
  end

  @doc """
  One page of For You, ranked by affinity, engagement and freshness.

  The clients page by the last post's id, and the ranking shifts between requests.
  So the first page stores the order, and later pages continue in it.

  ## Options
    * `:limit`  - max number of posts (default 20, max 40)
    * `:max_id` - the last post of the previous page

  A ranked feed has no "newer than" side, so `:min_id` and `:since_id` get nothing.
  """
  def algorithmic_timeline(identity_id, opts \\ []) do
    if Keyword.get(opts, :min_id) || Keyword.get(opts, :since_id) do
      []
    else
      identity_id
      |> ranked_ids(Keyword.get(opts, :max_id))
      |> load_page(identity_id, parse_limit(opts))
    end
  end

  # The ids that come after the cursor, best first.
  defp ranked_ids(identity_id, nil), do: rank_and_store(identity_id)

  defp ranked_ids(identity_id, max_id) do
    after_cursor = fn ids -> ids |> Enum.drop_while(&(&1 != max_id)) |> Enum.drop(1) end
    stored = Cache.get(ranking_key(identity_id)) || []

    if max_id in stored,
      do: after_cursor.(stored),
      else: identity_id |> rank_and_store() |> after_cursor.()
  end

  defp rank_and_store(identity_id) do
    signals =
      Signals
      |> where([s], s.identity_id == ^identity_id)
      |> Repo.all()
      |> Map.new(fn s -> {s.target_identity_id, s} end)

    now = DateTime.utc_now()

    ids =
      (followed_candidates(identity_id) ++ popular_candidates(identity_id))
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(&compute_score(&1, signals, now), :desc)
      |> Enum.take(@max_candidates)
      |> Enum.map(& &1.id)

    Cache.set(ranking_key(identity_id), ids, @ranking_ttl)
    ids
  end

  defp ranking_key(identity_id), do: "feed:foryou:order:#{identity_id}"

  # `apply_post_visibility` enforces the per-post audience gate, so a followed
  # user's direct or list posts don't leak through.
  defp followed_candidates(identity_id) do
    Post
    |> where([p], p.identity_id in subquery(followed_ids(identity_id)))
    |> where([p], is_nil(p.deleted_at) and not is_nil(p.published_at) and is_nil(p.parent_id))
    |> where([p], p.inserted_at >= ^cutoff())
    |> Visibility.apply_post_visibility(identity_id)
    |> Visibility.apply_block_filter(identity_id)
    |> Visibility.apply_mute_filter(identity_id)
    |> Visibility.apply_shadow_ban_filter(identity_id)
    |> Visibility.apply_suspension_filter()
    |> order_by([p], desc: p.inserted_at, desc: p.id)
    |> select_candidates()
  end

  defp popular_candidates(identity_id) do
    Post
    # `published_at` has an index, and leaves out old posts that only just reached us.
    |> where([p], p.published_at >= ^cutoff())
    |> where([p], p.identity_id not in subquery(followed_ids(identity_id)))
    |> where([p], p.reaction_count >= 1 or p.boost_count >= 1)
    |> Visibility.apply_public_feed_filter(identity_id)
    |> order_by([p], desc: p.reaction_count + p.boost_count, desc: p.id)
    |> select_candidates()
  end

  defp select_candidates(query) do
    query
    |> limit(@max_candidates)
    |> select([p], struct(p, [:id, :identity_id, :reaction_count, :boost_count, :inserted_at]))
    |> Repo.all()
  end

  # Filtered again here, so that a block, mute, deletion or hidden post applies at
  # once in the middle of a scroll. Home also keeps hidden posts by followed accounts.
  defp load_page([], _identity_id, _limit), do: []

  defp load_page(ids, identity_id, limit) do
    Post
    |> where([p], p.id in ^ids and is_nil(p.deleted_at))
    |> where([p], is_nil(p.hidden_at) or p.identity_id in subquery(followed_ids(identity_id)))
    |> Visibility.apply_post_visibility(identity_id)
    |> Visibility.apply_block_filter(identity_id)
    |> Visibility.apply_mute_filter(identity_id)
    |> Visibility.apply_shadow_ban_filter(identity_id)
    |> Visibility.apply_suspension_filter()
    |> order_by([p], fragment("array_position(?, ?)", type(^ids, {:array, Ecto.UUID}), p.id))
    |> limit(^limit)
    |> preload([:identity, :quote])
    |> Repo.all()
  end

  defp followed_ids(identity_id) do
    from f in Follow,
      where: f.follower_id == ^identity_id and f.status == :accepted,
      select: f.followee_id
  end

  defp cutoff, do: DateTime.add(DateTime.utc_now(), -@candidate_window_hours, :hour)

  @doc """
  Counts each local account's reactions and boosts of the last week per author,
  in the database. Remote accounts have no feed here to rank.
  """
  def precompute_signals do
    now = DateTime.utc_now()
    since = DateTime.add(now, -7, :day)

    boosts =
      from b in Boost,
        where: b.inserted_at >= ^since and is_nil(b.deleted_at),
        select: %{identity_id: b.identity_id, post_id: b.post_id}

    interactions =
      from r in Reaction,
        where: r.inserted_at >= ^since,
        select: %{identity_id: r.identity_id, post_id: r.post_id},
        union_all: ^boosts

    counts =
      from x in subquery(interactions),
        join: i in Identity,
        on: i.id == x.identity_id and i.is_local == true,
        join: p in Post,
        on: p.id == x.post_id and p.identity_id != x.identity_id,
        group_by: [x.identity_id, p.identity_id],
        select: %{
          id: fragment("gen_random_uuid()"),
          identity_id: x.identity_id,
          target_identity_id: p.identity_id,
          interaction_count: count(),
          last_interaction: type(^now, :utc_datetime_usec),
          inserted_at: type(^now, :utc_datetime_usec),
          updated_at: type(^now, :utc_datetime_usec)
        }

    Repo.insert_all(Signals, counts,
      on_conflict: {:replace, [:interaction_count, :last_interaction, :updated_at]},
      conflict_target: [:identity_id, :target_identity_id]
    )

    :ok
  end

  # --- Private ---

  defp compute_score(post, signals, now) do
    # Affinity (40%): interaction count with author
    affinity =
      case Map.get(signals, post.identity_id) do
        nil -> 0.0
        signal -> min(signal.interaction_count / 10.0, 1.0) * 0.4
      end

    # Engagement (20%): reactions + boosts normalized
    engagement = min((post.reaction_count + post.boost_count) / 20.0, 1.0) * 0.2

    # Freshness (10%): exponential decay over 48 hours
    age_hours = DateTime.diff(now, post.inserted_at, :second) / 3600.0
    freshness = :math.exp(-age_hours / 24.0) * 0.1

    affinity + engagement + freshness
  end

  defp parse_limit(opts) do
    opts
    |> Keyword.get(:limit, @default_limit)
    |> min(@max_limit)
    |> max(1)
  end

  defp tags_to_map(tags) when is_list(tags) do
    tags
    |> Enum.frequencies()
    |> Enum.into(%{}, fn {k, v} -> {to_string(k), v} end)
  end

  defp merge_tags(existing, new_tags) when is_list(new_tags) do
    new_map = tags_to_map(new_tags)

    Map.merge(existing, new_map, fn _k, v1, v2 ->
      (v1 || 0) + (v2 || 0)
    end)
  end
end
