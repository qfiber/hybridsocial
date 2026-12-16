defmodule HybridsocialWeb.Plugs.Idempotency do
  @moduledoc """
  Lets a client send a request again without doing it twice, through an
  `Idempotency-Key` header, as in Mastodon's API. Keys count per account and path.

  The action must assign `:created_id` when it succeeds, and answer with that
  resource when `:already_created_id` is assigned.
  """
  import Plug.Conn

  alias Hybridsocial.Idempotency

  # How often to look whether the first request has finished: 5 seconds in all.
  @tries 50
  @wait_ms 100

  def init(opts), do: opts

  def call(conn, _opts) do
    case get_req_header(conn, "idempotency-key") do
      [key | _] when key != "" ->
        hash = :crypto.hash(:sha256, [conn.request_path, 0, key]) |> Base.encode16(case: :lower)
        claim(conn, conn.assigns.current_identity.id, hash, @tries)

      _ ->
        conn
    end
  end

  defp claim(conn, _identity_id, _hash, 0) do
    conn
    |> put_resp_header("retry-after", "5")
    |> put_status(:conflict)
    |> Phoenix.Controller.json(%{error: "idempotency.in_progress"})
    |> halt()
  end

  defp claim(conn, identity_id, hash, tries) do
    case Idempotency.claim(identity_id, hash) do
      :new ->
        register_before_send(conn, &record(&1, identity_id, hash))

      {:done, id} ->
        assign(conn, :already_created_id, id)

      :busy ->
        Process.sleep(@wait_ms)
        claim(conn, identity_id, hash, tries - 1)
    end
  end

  defp record(conn, identity_id, hash) do
    case conn.assigns[:created_id] do
      nil -> Idempotency.release(identity_id, hash)
      id -> Idempotency.finish(identity_id, hash, id)
    end

    conn
  end
end
