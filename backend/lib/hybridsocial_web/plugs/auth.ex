defmodule HybridsocialWeb.Plugs.Auth do
  @moduledoc """
  Plug that authenticates requests via Bearer token.
  Sets `conn.assigns.current_identity` on success.
  Caches session validity in Valkey.
  """
  import Plug.Conn
  alias Hybridsocial.Auth.Token
  alias Hybridsocial.Accounts
  alias Hybridsocial.Cache.TokenCache

  def init(opts), do: opts

  def call(conn, _opts) do
    conn = Plug.Conn.fetch_cookies(conn)

    with {:ok, token} <- extract_token(conn),
         {:ok, claims} <- Token.verify_access_token(token),
         session when session != nil <- active_session(token),
         # Read fresh each time, so a suspension takes effect at once.
         %{is_suspended: false} = identity <- Accounts.get_identity(claims["sub"]) do
      # Update last activity (async, throttled via cache)
      token_hash = Token.hash_token(token)
      maybe_touch_session(token_hash, conn)

      conn
      |> assign(:current_identity, identity)
      |> assign(:current_token, token)
      |> assign(:current_session, session)
    else
      _ ->
        conn
    end
  end

  # Enforce server-side revocation on top of the stateless JWT: a token
  # whose oauth_tokens row was revoked (logout / revoke session / revoke
  # all devices) or has no live row must stop working, even though the JWT
  # itself can't be un-issued. Positive-cached in Valkey so the common
  # path stays DB-free; revocation invalidates the key for instant effect.
  #
  # The cached entry carries the grant (application_id + scopes) so
  # Plugs.RequireScope needs no second lookup.
  defp active_session(token) do
    token_hash = Token.hash_token(token)

    case TokenCache.session_active_cached(token_hash) do
      # The cache round-trips through JSON, so a hit comes back string-keyed.
      %{} = session ->
        normalize_session(session)

      # Written by an older release, before the grant was cached.
      true ->
        %{application_id: nil, scopes: []}

      _ ->
        case Hybridsocial.Auth.active_session(token_hash) do
          nil ->
            nil

          session ->
            TokenCache.cache_session_active(token_hash, session)
            session
        end
    end
  end

  defp normalize_session(session) do
    %{
      application_id: Map.get(session, "application_id", Map.get(session, :application_id)),
      scopes: Map.get(session, "scopes", Map.get(session, :scopes)) || []
    }
  end

  # Only update last_active_at every 5 minutes to avoid excessive writes
  defp maybe_touch_session(token_hash, conn) do
    cache_key = "session_touch:#{token_hash}"

    case safe_cache_raw_get(cache_key) do
      nil ->
        ip = get_client_ip(conn)
        safe_cache_raw_set(cache_key, "1", 300)
        spawn_session_touch(token_hash, ip)

      _ ->
        :ok
    end
  end

  # In test, run synchronously so the DB write happens inside the request's
  # sandbox. Spawning a Task would check out a separate connection that
  # outlives the test owner and floods CI logs with disconnect warnings.
  if Mix.env() == :test do
    defp spawn_session_touch(token_hash, ip) do
      Hybridsocial.Auth.touch_session(token_hash, ip)
      :ok
    end
  else
    defp spawn_session_touch(token_hash, ip) do
      Task.start(fn -> Hybridsocial.Auth.touch_session(token_hash, ip) end)
      :ok
    end
  end

  defp get_client_ip(conn) do
    case get_req_header(conn, "x-forwarded-for") do
      [ip | _] -> ip |> String.split(",") |> hd() |> String.trim()
      [] -> conn.remote_ip |> :inet.ntoa() |> to_string()
    end
  end

  defp safe_cache_raw_get(key) do
    try do
      Hybridsocial.Cache.get(key)
    rescue
      _ -> nil
    end
  end

  defp safe_cache_raw_set(key, value, ttl) do
    try do
      Hybridsocial.Cache.set(key, value, ttl)
    rescue
      _ -> :ok
    end
  end

  defp extract_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        {:ok, String.trim(token)}

      _ ->
        # Fallback: httpOnly cookie only (no query params — tokens in URLs leak to logs)
        case conn.cookies["hs_access"] do
          nil -> {:error, :no_token}
          token -> {:ok, token}
        end
    end
  end
end

defmodule HybridsocialWeb.Plugs.RequireAuth do
  @moduledoc """
  Plug that halts unauthenticated requests with 401.
  Must be used after HybridsocialWeb.Plugs.Auth.
  """
  import Plug.Conn
  import Phoenix.Controller, only: [json: 2]

  def init(opts), do: opts

  def call(conn, _opts) do
    if conn.assigns[:current_identity] do
      conn
    else
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "auth.unauthorized", message: "Authentication required"})
      |> halt()
    end
  end
end
