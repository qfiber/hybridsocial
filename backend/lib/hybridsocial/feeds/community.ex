defmodule Hybridsocial.Feeds.Community do
  @moduledoc """
  Explore's Shared tab: public posts boosted by this instance's members, one
  entry per post, newest boost first.

  Only a member's first few boosts of each day count
  (`community_feed_max_per_booster_per_day`), so one busy booster can't fill the
  feed. First rather than latest, so later boosts don't reorder or drop entries
  someone is scrolling past. Boosting your own post doesn't count.
  """
  import Ecto.Query

  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Config
  alias Hybridsocial.Feeds.Visibility
  alias Hybridsocial.Repo
  alias Hybridsocial.Social.{Boost, Post}

  @default_limit 20
  @max_limit 40
  @names_shown 3

  def enabled?, do: Config.get("community_feed_enabled", true) == true

  @doc """
  One page, as `{post, %{names: latest sharers, count: all sharers}}` tuples.

  Options: `:viewer_id`, `:local_only` (this instance's posts), `:max_id` (the
  last post of the previous page) and `:limit`.
  """
  def list(opts \\ []) do
    viewer_id = Keyword.get(opts, :viewer_id)
    entries = entries(viewer_id)

    case resolve_cursor(entries, Keyword.get(opts, :max_id)) do
      # An unknown cursor must not restart the feed from the top.
      :unknown ->
        []

      cursor ->
        posts =
          entries |> page_query(cursor, opts) |> Repo.all() |> Repo.preload([:identity, :quote])

        sharers = sharers(Enum.map(posts, & &1.id), viewer_id)
        Enum.map(posts, &{&1, summarize(sharers[&1.id])})
    end
  end

  defp page_query(entries, cursor, opts) do
    limit = opts |> Keyword.get(:limit, @default_limit) |> min(@max_limit) |> max(1)

    from(p in Post,
      join: e in subquery(entries),
      on: e.post_id == p.id,
      order_by: [desc: e.last_boost_at, desc: e.post_id],
      limit: ^limit
    )
    |> Visibility.apply_public_feed_filter(Keyword.get(opts, :viewer_id))
    |> local_only(Keyword.get(opts, :local_only, false))
    |> apply_cursor(cursor)
  end

  defp local_only(query, true), do: where(query, [author: i], i.is_local == true)
  defp local_only(query, _), do: query

  defp apply_cursor(query, nil), do: query

  defp apply_cursor(query, {boosted_at, post_id}) do
    where(
      query,
      [p, e],
      fragment(
        "(?, ?) < (?, ?)",
        e.last_boost_at,
        e.post_id,
        ^boosted_at,
        type(^post_id, Ecto.UUID)
      )
    )
  end

  defp resolve_cursor(_entries, nil), do: nil

  defp resolve_cursor(entries, max_id) do
    with {:ok, id} <- Ecto.UUID.cast(max_id),
         %{last_boost_at: boosted_at} <-
           Repo.one(from(e in subquery(entries), where: e.post_id == ^id)) do
      {boosted_at, id}
    else
      _ -> :unknown
    end
  end

  # One row per post: when it was last boosted, counting capped boosts only.
  defp entries(viewer_id) do
    cap = max(Config.get("community_feed_max_per_booster_per_day", 3), 1)

    ranked =
      from(b in local_boosts(),
        select: %{
          post_id: b.post_id,
          identity_id: b.identity_id,
          inserted_at: b.inserted_at,
          nth:
            over(row_number(),
              partition_by: [b.identity_id, fragment("?::date", b.inserted_at)],
              order_by: [b.inserted_at, b.id]
            )
        }
      )

    from(b in subquery(ranked),
      where: b.nth <= ^cap,
      group_by: b.post_id,
      select: %{post_id: b.post_id, last_boost_at: max(b.inserted_at)}
    )
    |> visible_boosters(viewer_id)
  end

  # A locked member's activity is for their followers, so it isn't named here.
  defp local_boosts do
    days = Config.get("community_feed_window_days", 30)
    cutoff = DateTime.add(DateTime.utc_now(), -days, :day)

    from(b in Boost,
      join: i in Identity,
      on: i.id == b.identity_id,
      join: p in Post,
      on: p.id == b.post_id,
      where: i.is_local == true and i.is_locked == false and is_nil(i.deleted_at),
      where: b.inserted_at >= ^cutoff and is_nil(b.deleted_at),
      where: b.identity_id != p.identity_id and p.visibility == "public",
      where: b.identity_id not in subquery(Visibility.publicly_hidden_author_ids())
    )
  end

  defp visible_boosters(query, nil), do: query

  # These filters read `identity_id` off the first binding: here, the booster.
  defp visible_boosters(query, viewer_id) do
    boosts_muted =
      from(m in "boost_mutes",
        where: m.muter_id == type(^viewer_id, Ecto.UUID),
        select: type(m.target_id, Ecto.UUID)
      )

    query
    |> Visibility.apply_block_filter(viewer_id)
    |> Visibility.apply_mute_filter(viewer_id)
    |> where([b], b.identity_id not in subquery(boosts_muted))
  end

  defp sharers([], _viewer_id), do: %{}

  # Everyone who shared it, including boosts past the cap.
  defp sharers(post_ids, viewer_id) do
    from([b, i] in local_boosts(),
      where: b.post_id in ^post_ids,
      order_by: [desc: b.inserted_at, desc: b.id],
      select: {b.post_id, coalesce(fragment("nullif(?, '')", i.display_name), i.handle)}
    )
    |> visible_boosters(viewer_id)
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp summarize(names) do
    names = names || []
    %{names: Enum.take(names, @names_shown), count: length(names)}
  end
end
