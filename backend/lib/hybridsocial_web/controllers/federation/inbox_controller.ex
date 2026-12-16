defmodule HybridsocialWeb.Federation.InboxController do
  use HybridsocialWeb, :controller

  alias Hybridsocial.Federation
  alias Hybridsocial.Federation.{ActivityMapper, Inbox, InboxQueue}

  plug HybridsocialWeb.Plugs.DigestPlug

  require Logger

  @doc """
  Handles POST to /actors/:id/inbox (actor-specific inbox).
  """
  def actor_inbox(conn, _params) do
    # Use body_params, not the merged params — the route's :id would
    # otherwise shadow the activity's own "id" field.
    process_inbox(conn, conn.body_params)
  end

  @doc """
  Handles POST to /inbox (shared inbox).
  """
  def shared_inbox(conn, _params) do
    process_inbox(conn, conn.body_params)
  end

  # Checks what can be told from the activity alone and stores it. What it does
  # here, and anything that asks other servers, is left to `InboxQueue`.
  defp process_inbox(conn, activity) do
    with {:ok, key_id} <- verify_http_signature(conn),
         :ok <- check_sender_policy(activity),
         false <- InboxQueue.processed?(activity),
         {:ok, source} <- InboxQueue.authorize(activity, key_id),
         :ok <- check_activity(activity, source) do
      InboxQueue.enqueue(activity, key_id)

      conn
      |> put_status(202)
      |> json(%{status: "accepted"})
    else
      {:error, :signature_invalid} ->
        if activity["type"] == "Delete" do
          # Mastodon's rule: an unverifiable Delete is acknowledged and
          # dropped, never applied. It is almost always an account's farewell
          # signed with a key that already 410s, or a forwarded Delete whose
          # object is gone at its origin; a 401 only makes the peer retry
          # something that can never verify.
          conn
          |> put_status(202)
          |> json(%{status: "accepted"})
        else
          conn
          |> put_status(401)
          |> json(%{error: "Invalid HTTP signature"})
        end

      {:error, :domain_suspended} ->
        conn
        |> put_status(403)
        |> json(%{error: "Domain suspended"})

      true ->
        # Silently accept duplicates to be idempotent
        conn
        |> put_status(202)
        |> json(%{status: "accepted"})

      {:error, reason} ->
        Logger.warning("Inbox refused an activity: #{inspect(reason)}")

        conn
        |> put_status(422)
        |> json(%{error: "Unprocessable activity"})
    end
  end

  # A forwarded one may hold just a link; its object comes from the origin.
  defp check_activity(_activity, {:origin, _object_id}), do: :ok
  defp check_activity(activity, :sender), do: Inbox.check(activity)

  # Verify HTTP signatures on incoming federation requests. Returns
  # `{:ok, key_id}` so `InboxQueue.authorize/2` can check the key's server
  # against the claimed actor's.
  defp verify_http_signature(conn) do
    if Application.get_env(:hybridsocial, :federation_signature_check, true) do
      case Hybridsocial.Federation.HTTPSignature.verify(conn) do
        {:ok, key_id} ->
          {:ok, key_id}

        {:error, reason} ->
          Logger.warning("HTTP signature verification failed: #{inspect(reason)}")
          {:error, :signature_invalid}
      end
    else
      # Test/dev bypass — never used in production.
      {:ok, nil}
    end
  end

  # Check instance policy for the sender's domain using the Federation context.
  defp check_sender_policy(%{"actor" => actor_ap_id}) when is_binary(actor_ap_id) do
    domain = ActivityMapper.extract_domain(actor_ap_id)

    if domain do
      if Federation.domain_allowed?(domain) do
        :ok
      else
        {:error, :domain_suspended}
      end
    else
      {:error, :invalid_actor}
    end
  end

  defp check_sender_policy(_), do: {:error, :missing_actor}
end
