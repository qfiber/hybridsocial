defmodule HybridsocialWeb.Api.V1.StreamingController do
  @moduledoc """
  SSE streaming controller for real-time updates.

  Uses chunked transfer encoding to stream Server-Sent Events (SSE) to clients.
  """
  use HybridsocialWeb, :controller

  alias Hybridsocial.Feeds.Visibility
  alias Hybridsocial.Groups

  @doc """
  Streams user-specific events: notifications, home timeline updates, DM notifications.
  Requires authentication.
  """
  def user(conn, _params) do
    identity = conn.assigns.current_identity

    conn = start_sse(conn)

    Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "user:#{identity.id}")

    listen_loop(conn, identity.id)
  end

  @doc """
  Streams public timeline updates. Authentication optional.
  """
  def public(conn, _params) do
    conn = start_sse(conn)

    Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "timeline:public")

    listen_loop(conn, conn.assigns[:current_identity] && conn.assigns.current_identity.id, true)
  end

  @doc """
  Streams posts with a specific hashtag. Authentication optional.
  """
  def hashtag(conn, %{"tag" => tag}) do
    conn = start_sse(conn)

    Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "hashtag:#{tag}")

    listen_loop(conn, conn.assigns[:current_identity] && conn.assigns.current_identity.id, true)
  end

  @doc """
  Streams posts from list members. Requires authentication.
  """
  def list(conn, %{"id" => list_id}) do
    conn = start_sse(conn)

    Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "list:#{list_id}")

    listen_loop(conn)
  end

  @doc """
  Streams new group posts. Requires authentication, and membership unless the
  group is public, like the group timeline.
  """
  def group(conn, %{"id" => group_id}) do
    group = Groups.get_group(group_id)

    cond do
      is_nil(group) ->
        conn |> put_status(:not_found) |> json(%{error: "group.not_found"})

      group.visibility != :public and
          not Groups.member?(group_id, conn.assigns.current_identity.id) ->
        conn |> put_status(:forbidden) |> json(%{error: "group.forbidden"})

      true ->
        conn = start_sse(conn)

        Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "group:#{group_id}")

        listen_loop(conn)
    end
  end

  @doc """
  Streams update events for a single post. Used by the composer to
  show a live "edited" indicator when the author edits a post the
  user is currently replying to.

  Subscription is intentionally instance-scoped (authenticated
  pipeline) — federation peers see updates via Update activities,
  not this stream.
  """
  def post(conn, %{"id" => post_id}) do
    conn = start_sse(conn)

    Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "post:#{post_id}")

    listen_loop(conn)
  end

  defp start_sse(conn) do
    if identity = conn.assigns[:current_identity] do
      Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "session:#{identity.id}")
    end

    conn
    |> put_resp_content_type("text/event-stream")
    |> put_resp_header("cache-control", "no-cache")
    |> put_resp_header("x-accel-buffering", "no")
    |> send_chunked(200)
  end

  @doc """
  Whether a public stream event may go to this viewer. A locked account's posts
  aren't sent to anonymous viewers, though its public posts stay on the stream
  for logged-in members.
  """
  def deliver_to_viewer?(_payload, viewer_id) when not is_nil(viewer_id), do: true

  def deliver_to_viewer?(payload, nil) when is_map(payload) do
    case payload[:account] || payload["account"] do
      # Posts say so themselves: this runs for every open stream.
      %{is_locked: locked?} when is_boolean(locked?) -> not locked?
      %{"is_locked" => locked?} when is_boolean(locked?) -> not locked?
      %{} = account -> not locked?(account[:id] || account["id"])
      _ -> true
    end
  end

  def deliver_to_viewer?(_payload, nil), do: true

  defp locked?(nil), do: false
  defp locked?(author_id), do: MapSet.size(Visibility.locked_among([author_id])) > 0

  # `public_stream?` marks streams anyone can open, so events are checked per viewer.
  defp listen_loop(conn, viewer_id \\ nil, public_stream? \\ false) do
    receive do
      %{event: event, payload: payload} ->
        if public_stream? and not deliver_to_viewer?(payload, viewer_id) do
          listen_loop(conn, viewer_id, public_stream?)
        else
          # DM "delivered" tick: when this user's stream is about to receive
          # a new chat message and they're not the sender, mark the
          # delivery_status row as delivered. Fire-and-forget so the SSE
          # push isn't blocked by a DB write.
          maybe_mark_delivered(viewer_id, event, payload)

          data = if is_binary(payload), do: payload, else: Jason.encode!(payload)

          case Plug.Conn.chunk(conn, "event: #{event}\ndata: #{data}\n\n") do
            {:ok, conn} ->
              listen_loop(conn, viewer_id, public_stream?)

            {:error, :closed} ->
              conn
          end
        end

      :account_suspended ->
        conn

      :heartbeat ->
        heartbeat(conn, viewer_id, public_stream?)
    after
      # Send a heartbeat comment every 30 seconds to keep connection alive
      30_000 ->
        heartbeat(conn, viewer_id, public_stream?)
    end
  end

  defp heartbeat(conn, viewer_id, public_stream?) do
    case Plug.Conn.chunk(conn, ":heartbeat\n\n") do
      {:ok, conn} ->
        listen_loop(conn, viewer_id, public_stream?)

      {:error, :closed} ->
        conn
    end
  end

  defp maybe_mark_delivered(nil, _event, _payload), do: :ok

  defp maybe_mark_delivered(viewer_id, "chat.new_message", payload) when is_map(payload) do
    message_id = payload[:id] || payload["id"]
    sender = payload[:sender] || payload["sender"]
    sender_id = if is_map(sender), do: sender[:id] || sender["id"]

    if is_binary(message_id) and sender_id != viewer_id do
      Task.Supervisor.start_child(Hybridsocial.TaskSupervisor, fn ->
        Hybridsocial.Messaging.mark_delivered(message_id, viewer_id)
      end)
    end

    :ok
  end

  defp maybe_mark_delivered(_viewer_id, _event, _payload), do: :ok
end
