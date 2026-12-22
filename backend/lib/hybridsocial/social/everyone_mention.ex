defmodule Hybridsocial.Social.EveryoneMention do
  @moduledoc """
  `@everyone` / `@الكل` in a post notifies the author's local followers (#411).

  The `everyone_mentions` table is both the queue, so a restart loses nothing,
  and the record that the daily limit counts. A post has at most one row, written
  when it is published: adding the word in an edit notifies nobody.
  """
  use Ecto.Schema

  import Ecto.Query

  alias Hybridsocial.Accounts.{Identity, Trust}
  alias Hybridsocial.{Config, Notifications, Repo}
  alias Hybridsocial.Notifications.{Notification, Preference}
  alias Hybridsocial.Social.{Block, EveryoneMentionWorker, Follow, Post, PostMention, Posts}

  @handle "everyone"
  # Not `@everyone@other.server`, which is someone's account there, and not the
  # start of a longer word.
  @regex ~r/(?<![a-zA-Z0-9_@.\/])@(?:everyone|الكل)(?![\p{L}\p{M}\p{N}_@])/iu

  @batch 100
  @max_attempts 3
  # Without progress for this long, it was cut off (node restarted).
  @stuck_after_seconds 300

  @primary_key {:post_id, :binary_id, autogenerate: false}
  schema "everyone_mentions" do
    field :identity_id, :binary_id
    field :attempts, :integer, default: 0
    field :run_at, :utc_datetime_usec
    field :done_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
  end

  def regex, do: @regex

  @doc "Whether the text mentions everyone."
  def mentioned?(text), do: is_binary(text) and Regex.match?(@regex, text)

  @doc "Whether no account may have this handle, as it means everyone."
  def reserved_handle?(handle), do: String.downcase(handle) == @handle

  @doc "How many such posts an account may write in 24 hours. 0 turns the feature off."
  def per_day do
    case Config.get("everyone_mentions_per_day", 1) do
      n when is_integer(n) and n > 0 -> n
      _ -> 0
    end
  end

  def enabled?, do: per_day() > 0

  @doc "Whether the account used up its mentions of everyone for now."
  def limit_reached?(identity_id) do
    since = DateTime.add(DateTime.utc_now(), -1, :day)

    used =
      from(e in __MODULE__, where: e.identity_id == ^identity_id and e.inserted_at > ^since)
      |> Repo.aggregate(:count)

    used >= per_day()
  end

  @doc """
  Queues the notifications of a post that was just published. Does nothing when
  its author may not notify everyone, which `Posts.create_post/3` has already
  told them, unless the post was scheduled.
  """
  def enqueue(%Post{visibility: visibility, content: content} = post) do
    if visibility != "direct" and enabled?() and mentioned?(content) do
      {:ok, _} = Repo.transaction(fn -> insert_within_limit(post) end)
      EveryoneMentionWorker.wake()
    end

    :ok
  end

  defp insert_within_limit(post) do
    # Locked, so that two posts at once can't both be the last one allowed.
    author =
      Repo.one!(from i in Identity, where: i.id == ^post.identity_id, lock: "FOR NO KEY UPDATE")

    if may_notify?(author) and not limit_reached?(author.id) do
      now = DateTime.utc_now()

      Repo.insert!(
        %__MODULE__{post_id: post.id, identity_id: author.id, run_at: now, inserted_at: now},
        on_conflict: :nothing
      )
    end
  end

  defp may_notify?(author) do
    is_nil(author.deleted_at) and is_nil(author.suspended_at) and not author.is_shadow_banned and
      not Identity.silenced?(author) and Trust.check_everyone(author) == :ok
  end

  @doc "Takes up to `limit` posts to notify about now, oldest first."
  def claim(limit) do
    now = DateTime.utc_now()

    ids =
      from(e in __MODULE__,
        where: is_nil(e.done_at) and e.run_at <= ^now and e.attempts < @max_attempts,
        order_by: e.run_at,
        limit: ^limit,
        lock: "FOR UPDATE SKIP LOCKED",
        select: e.post_id
      )

    {_count, rows} =
      from(e in __MODULE__, where: e.post_id in subquery(ids), select: e)
      |> Repo.update_all(set: [run_at: lease()], inc: [attempts: 1])

    rows
  end

  @doc "Notifies the followers. After a crash, only those not notified yet."
  def process(%__MODULE__{} = row) do
    case Posts.get_post(row.post_id) do
      nil -> :ok
      post -> notify_batches(post, thread_posts(post), "00000000-0000-0000-0000-000000000000")
    end

    save(row.post_id, done_at: DateTime.utc_now())
  end

  # shortcut: one follower at a time, about 10 queries each. Insert in bulk if
  # accounts reach many tens of thousands of local followers.
  defp notify_batches(post, thread, after_id) do
    case follower_ids(post, thread, after_id) do
      [] ->
        :ok

      ids ->
        for id <- ids, Enum.all?([post | thread], &Posts.viewer_can_read?(&1, id)) do
          Notifications.notify_mention_everyone(post, id)
        end

        save(post.id, run_at: lease())
        notify_batches(post, thread, List.last(ids))
    end
  end

  # A comment reaches only those who may also see what it is under.
  defp thread_posts(post) do
    [post.parent_id, post.root_id]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.map(&Posts.get_post/1)
    |> Enum.reject(&is_nil/1)
  end

  defp follower_ids(post, thread, after_id) do
    author_ids = Enum.uniq(for p <- [post | thread], do: p.identity_id)
    # These get a reply notification.
    parent_author_ids = for p <- thread, p.id == post.parent_id, do: p.identity_id

    from(f in Follow,
      as: :follow,
      join: i in assoc(f, :follower),
      where: f.followee_id == ^post.identity_id and f.status == :accepted,
      where: f.follower_id > ^after_id and f.follower_id not in ^parent_author_ids,
      where: i.is_local and is_nil(i.deleted_at) and is_nil(i.suspended_at),
      where: not exists(blocks_with(author_ids)) and not exists(named_in(post)),
      where: not exists(turned_off()) and not exists(already_notified(post)),
      order_by: f.follower_id,
      limit: @batch,
      select: f.follower_id
    )
    |> Repo.all()
  end

  defp blocks_with(author_ids) do
    from b in Block,
      where:
        (b.blocker_id == parent_as(:follow).follower_id and b.blocked_id in ^author_ids) or
          (b.blocked_id == parent_as(:follow).follower_id and b.blocker_id in ^author_ids)
  end

  # These get an ordinary mention.
  defp named_in(post) do
    from m in PostMention,
      where: m.post_id == ^post.id and m.identity_id == parent_as(:follow).follower_id
  end

  defp turned_off do
    from p in Preference,
      where: p.identity_id == parent_as(:follow).follower_id and p.type == "mention_everyone",
      where: not p.in_app and not p.push and not p.email
  end

  defp already_notified(post) do
    from n in Notification,
      where: n.recipient_id == parent_as(:follow).follower_id,
      where: n.type == "mention_everyone" and n.target_id == ^post.id
  end

  defp save(post_id, set) do
    Repo.update_all(from(e in __MODULE__, where: e.post_id == ^post_id), set: set)
    :ok
  end

  defp lease, do: DateTime.add(DateTime.utc_now(), @stuck_after_seconds, :second)
end
