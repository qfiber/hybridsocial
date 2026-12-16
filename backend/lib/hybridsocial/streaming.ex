defmodule Hybridsocial.Streaming do
  @moduledoc """
  Streaming context. Broadcasts events to both local PubSub and NATS
  for multi-node real-time updates.
  """

  alias Phoenix.PubSub

  @pubsub Hybridsocial.PubSub
  @nats_subject "live.events"
  # Followers per NATS message, to stay well under its 1 MB limit.
  @topics_per_message 5_000

  def broadcast_post(post) do
    event = %{event: "update", payload: post}
    visibility = post[:visibility] || post["visibility"]
    author_id = author_id_from(post)
    group_id = post[:group_id] || post["group_id"]

    tags = tag_names(post[:tags] || post["tags"] || [])
    hidden? = Hybridsocial.Moderation.any_hashtag_hidden?(tags)

    # A post carrying a hidden hashtag still reaches its author and followers,
    # but must not arrive on public streams after being filtered from the feeds.
    # Public + unlisted land on the explore/public stream. Anyone can open a
    # hashtag stream, so those take the same rule as the hashtag timeline.
    public = if visibility in ["public", "unlisted"] and not hidden?, do: ["timeline:public"]
    tagged = if visibility == "public" and not hidden?, do: Enum.map(tags, &"hashtag:#{&1}")

    broadcast(
      List.wrap(public) ++
        List.wrap(tagged) ++
        if(author_id, do: ["user:#{author_id}"], else: []) ++
        if(group_id, do: ["group:#{group_id}"], else: []),
      event
    )

    # Direct posts reach the recipient another way.
    if author_id && visibility in ["public", "unlisted", "followers"],
      do: async(fn -> fan_out_to_followers(author_id, event) end)

    :ok
  end

  defp tag_names(tags) when is_list(tags) do
    tags
    |> Enum.map(fn tag -> if is_map(tag), do: tag["name"] || tag[:name], else: tag end)
    |> Enum.filter(&is_binary/1)
  end

  defp tag_names(_), do: []

  # Author id may arrive flat (account_id) or nested (account.id).
  # PostSerializer nests; older call sites passed a flat struct.
  defp author_id_from(post) do
    post[:account_id] || post["account_id"] ||
      get_in(post, [:account, :id]) || get_in(post, ["account", "id"]) ||
      post[:identity_id] || post["identity_id"]
  end

  # Every local follower's own stream picks the post up and shows the
  # "N new posts" banner. Remote followers have no stream here.
  defp fan_out_to_followers(author_id, event) do
    import Ecto.Query

    from(f in Hybridsocial.Social.Follow,
      join: i in assoc(f, :follower),
      where: f.followee_id == ^author_id and f.status == :accepted and i.is_local == true,
      select: f.follower_id
    )
    |> Hybridsocial.Repo.all()
    |> Enum.map(&"user:#{&1}")
    |> Enum.chunk_every(@topics_per_message)
    |> Enum.each(&broadcast(&1, event))
  end

  def broadcast_notification(notification) do
    user_id = notification[:account_id] || notification["account_id"]

    if user_id,
      do: broadcast(["user:#{user_id}"], %{event: "notification", payload: notification})

    :ok
  end

  def broadcast_delete(post_id),
    do: broadcast(["timeline:public"], %{event: "delete", payload: post_id})

  def broadcast_dm(conversation_id, message),
    do: broadcast(["direct:#{conversation_id}"], %{event: "conversation", payload: message})

  # One NATS message for all the topics, so a post is encoded once however many
  # people follow its author.
  defp broadcast(topics, event) do
    Enum.each(topics, &PubSub.broadcast(@pubsub, &1, event))

    Hybridsocial.Nats.publish(
      @nats_subject,
      Map.merge(event, %{topics: topics, node: node(), instance: instance()})
    )

    :ok
  rescue
    # An event other nodes miss must not fail the post.
    _ -> :ok
  end

  @doc "The NATS subject that live events travel on."
  def nats_subject, do: @nats_subject

  @doc """
  Hands an event from another node to the streams open on this one. This node's
  own come back from NATS as well, and a connected Erlang node's already came
  through PubSub: those are dropped.
  """
  def receive_remote(%{"topics" => topics, "event" => event, "payload" => payload} = message) do
    unless message["instance"] == instance() or
             message["node"] in Enum.map(Node.list(), &to_string/1) do
      Enum.each(topics, &PubSub.local_broadcast(@pubsub, &1, %{event: event, payload: payload}))
    end

    :ok
  end

  def receive_remote(_message), do: :ok

  # Tells running copies apart, as they may all have the same node name.
  defp instance, do: :persistent_term.get({__MODULE__, :instance}, nil)

  @doc "Called once, at start-up."
  def name_instance do
    :persistent_term.put({__MODULE__, :instance}, Ecto.UUID.generate())
  end

  # In test, run in the caller, whose sandbox connection this needs.
  if Mix.env() == :test do
    defp async(fun), do: fun.()
  else
    defp async(fun), do: Task.Supervisor.start_child(Hybridsocial.TaskSupervisor, fun)
  end
end
