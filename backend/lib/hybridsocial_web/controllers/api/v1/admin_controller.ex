defmodule HybridsocialWeb.Api.V1.AdminController do
  use HybridsocialWeb, :controller

  alias Hybridsocial.Social.PostRateLimit

  alias Hybridsocial.Moderation
  alias Hybridsocial.Federation
  alias Hybridsocial.Accounts
  alias Hybridsocial.Social.Posts
  alias Hybridsocial.Auth.RBAC
  alias Hybridsocial.Config.Registry
  import HybridsocialWeb.Helpers.Pagination, only: [clamp_limit: 1]

  # ── Permission helper ──────────────────────────────────────────────

  defp require_permission(conn, permission) do
    identity = conn.assigns.current_identity

    if RBAC.has_permission?(identity.id, permission) do
      :ok
    else
      {:error, permission}
    end
  end

  # See `RBAC.check_holds_all/2`.
  defp require_power_over(conn, target_id) do
    RBAC.check_holds_all(conn.assigns.current_identity.id, RBAC.get_permissions(target_id))
  end

  # An unknown role passes: the action itself answers "not found".
  defp require_power_of_role(conn, role_name) when is_binary(role_name) do
    case RBAC.get_role(role_name) do
      {:ok, role} ->
        RBAC.check_holds_all(
          conn.assigns.current_identity.id,
          RBAC.role_permission_names(role.id)
        )

      _ ->
        :ok
    end
  end

  defp require_power_of_role(_conn, _role_name), do: :ok

  defp deny(conn, permission) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "permission.denied", required: permission})
  end

  # ── Service metrics ──────────────────────────────────────────────────

  def metrics_summary(conn, _params) do
    json(conn, %{services: Hybridsocial.Metrics.Query.summary()})
  end

  def metrics_series(conn, %{"service" => service, "metric" => metric} = params) do
    window = Map.get(params, "window", "1h")

    case Hybridsocial.Metrics.Query.series(service, metric, window) do
      {:error, :invalid_window} ->
        conn |> put_status(:bad_request) |> json(%{error: "invalid_window"})

      payload ->
        json(conn, payload)
    end
  end

  # ── Dashboard ─────────────────────────────────────────────────────────

  def dashboard(conn, _params) do
    import Ecto.Query
    alias Hybridsocial.Repo
    alias Hybridsocial.Accounts.Identity
    alias Hybridsocial.Social.Post
    alias Hybridsocial.Moderation.Report

    # Core stats — local top-level users only. Federated identities
    # live in the same table; mixing them into "total users" would
    # inflate the headline number the moment a single remote account
    # fetched a profile. The earlier ap_actor_url IS NULL filter was
    # wrong because every local user *also* has an ap_actor_url (their
    # own federation URL) — what marks a row as local is that URL's
    # host matching this instance's. Subaccounts (bots/pages/groups)
    # are excluded by both the type guard and parent_identity_id.
    local_host = URI.parse(HybridsocialWeb.Endpoint.url()).host

    total_users =
      Identity
      |> where(
        [i],
        i.type == "user" and is_nil(i.deleted_at) and is_nil(i.parent_identity_id) and
          (is_nil(i.ap_actor_url) or
             fragment("split_part(?, '/', 3) = ?", i.ap_actor_url, ^local_host))
      )
      |> Repo.aggregate(:count)

    total_posts =
      Post
      |> where([p], is_nil(p.deleted_at))
      |> Repo.aggregate(:count)

    known_instances =
      Identity
      |> where([i], not is_nil(i.ap_actor_url) and is_nil(i.deleted_at))
      |> select([i], fragment("count(distinct split_part(?, '/', 3))", i.ap_actor_url))
      |> Repo.one() || 0

    open_reports =
      Report
      |> where([r], r.status == "pending")
      |> Repo.aggregate(:count)

    pending_verifications = Hybridsocial.Premium.pending_verification_count()

    # Service health checks
    services = check_services()

    json(conn, %{
      total_users: total_users,
      total_posts: total_posts,
      known_instances: known_instances,
      open_reports: open_reports,
      pending_verifications: pending_verifications,
      services: services
    })
  end

  defp check_services do
    %{
      valkey: check_valkey(),
      opensearch: check_opensearch(),
      nats: check_nats(),
      database: check_database()
    }
  end

  defp check_valkey do
    try do
      case Redix.command(:valkey_0, ["PING"]) do
        {:ok, "PONG"} ->
          {:ok, server_info} = Redix.command(:valkey_0, ["INFO", "server"])
          {:ok, memory_info} = Redix.command(:valkey_0, ["INFO", "memory"])
          {:ok, keyspace_info} = Redix.command(:valkey_0, ["INFO", "keyspace"])
          {:ok, clients_info} = Redix.command(:valkey_0, ["INFO", "clients"])
          {:ok, db_size} = Redix.command(:valkey_0, ["DBSIZE"])

          %{
            status: "up",
            version: parse_info_field(server_info, "redis_version"),
            uptime_seconds: parse_info_int(server_info, "uptime_in_seconds"),
            memory: parse_info_field(memory_info, "used_memory_human"),
            memory_peak: parse_info_field(memory_info, "used_memory_peak_human"),
            total_keys: db_size,
            connected_clients: parse_info_int(clients_info, "connected_clients"),
            keyspace: parse_keyspace(keyspace_info)
          }

        _ ->
          %{status: "down", error: "Unexpected response"}
      end
    rescue
      e -> %{status: "down", error: Exception.message(e)}
    end
  end

  defp parse_info_field(info, field) do
    info
    |> String.split("\n")
    |> Enum.find_value("unknown", fn line ->
      if String.starts_with?(line, "#{field}:") do
        line |> String.split(":", parts: 2) |> List.last() |> String.trim()
      end
    end)
  end

  defp parse_info_int(info, field) do
    case parse_info_field(info, field) do
      "unknown" -> 0
      val -> String.to_integer(val)
    end
  end

  defp parse_keyspace(info) do
    # Parse lines like "db0:keys=42,expires=10,avg_ttl=300000"
    info
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "db"))
    |> Enum.map(fn line ->
      [db, stats] = String.split(line, ":", parts: 2)

      pairs =
        stats
        |> String.trim()
        |> String.split(",")
        |> Enum.map(fn pair ->
          [k, v] = String.split(pair, "=")
          {k, v}
        end)
        |> Map.new()

      %{db: String.trim(db), keys: pairs["keys"] || "0", expires: pairs["expires"] || "0"}
    end)
  end

  defp check_opensearch do
    # Search backend is operator-configurable — instances on the
    # built-in PostgreSQL search don't run an OpenSearch node at all,
    # and a "down" badge for an intentionally absent service is just
    # noise that makes the dashboard look broken.
    case Hybridsocial.Config.get("search_backend", "postgresql") do
      "opensearch" -> probe_opensearch()
      _ -> %{status: "not_configured", backend: "postgresql"}
    end
  end

  defp probe_opensearch do
    url = Application.get_env(:hybridsocial, :opensearch_url, "http://localhost:9200")

    try do
      cluster_info = os_fetch_json(url)
      health = os_fetch_json("#{url}/_cluster/health")
      indices = os_fetch_indices(url)

      if cluster_info do
        %{
          status: if(health && health["status"] == "green", do: "up", else: "degraded"),
          version: get_in(cluster_info, ["version", "number"]) || "unknown",
          cluster_name: cluster_info["cluster_name"] || "unknown",
          cluster_health: health["status"] || "unknown",
          node_count: health["number_of_nodes"] || 0,
          active_shards: health["active_shards"] || 0,
          indices: indices
        }
      else
        %{status: "down", error: "Cannot reach OpenSearch"}
      end
    rescue
      e -> %{status: "down", error: Exception.message(e)}
    end
  end

  defp os_fetch_json(url) do
    case Hybridsocial.HTTP.get(url, [], recv_timeout: 5_000, timeout: 5_000) do
      {:ok, %{status_code: 200, body: body}} -> Jason.decode!(body)
      _ -> nil
    end
  end

  defp os_fetch_indices(url) do
    case Hybridsocial.HTTP.get("#{url}/_cat/indices?format=json", [],
           recv_timeout: 5_000,
           timeout: 5_000
         ) do
      {:ok, %{status_code: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, list} when is_list(list) ->
            Enum.map(list, fn idx ->
              %{
                name: idx["index"],
                health: idx["health"],
                docs_count: idx["docs.count"],
                store_size: idx["store.size"],
                status: idx["status"]
              }
            end)

          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp check_nats do
    nats_host = Application.get_env(:hybridsocial, :nats_host, "localhost")
    nats_port = Application.get_env(:hybridsocial, :nats_port, 4222)
    monitoring_port = Application.get_env(:hybridsocial, :nats_monitoring_port, 8222)

    try do
      port_status = nats_check_port(nats_host, nats_port)

      if port_status == :up do
        server_info = nats_monitoring_fetch(nats_host, monitoring_port, "/varz")
        jetstream_info = nats_monitoring_fetch(nats_host, monitoring_port, "/jsz")
        nats_build_status(server_info, jetstream_info)
      else
        %{status: "down", error: "Cannot connect to NATS on port #{nats_port}"}
      end
    rescue
      e -> %{status: "down", error: Exception.message(e)}
    end
  end

  defp nats_check_port(host, port) do
    case :gen_tcp.connect(to_charlist(host), port, [], 3_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :up

      {:error, _} ->
        :down
    end
  end

  defp nats_monitoring_fetch(host, port, path) do
    case Hybridsocial.HTTP.get("http://#{host}:#{port}#{path}", [],
           recv_timeout: 3_000,
           timeout: 3_000
         ) do
      {:ok, %{status_code: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, data} -> data
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp nats_build_status(server_info, jetstream_info) do
    app_connected = Hybridsocial.Nats.connected?()

    %{
      status: "up",
      integration: if(app_connected, do: "active", else: "connecting"),
      app_connected: app_connected,
      note:
        if(app_connected,
          do: "NATS connected. Carrying live events between servers.",
          else: "NATS server running. Application connecting..."
        )
    }
    |> maybe_merge_server_info(server_info)
    |> maybe_merge_jetstream_info(jetstream_info)
  end

  defp maybe_merge_server_info(result, nil), do: result

  defp maybe_merge_server_info(result, info) do
    Map.merge(result, %{
      version: info["version"] || "unknown",
      # `/varz` returns `uptime` as a human string like "3h26m21s",
      # not seconds — the dashboard's formatUptime treats it as a
      # number and prints NaNm. Compute seconds from the `start` and
      # `now` ISO timestamps in the same payload.
      uptime_seconds: nats_uptime_seconds(info),
      connections: info["connections"] || 0,
      total_messages: info["in_msgs"] || 0,
      total_bytes: info["in_bytes"] || 0
    })
  end

  defp nats_uptime_seconds(info) do
    with start_str when is_binary(start_str) <- info["start"],
         now_str when is_binary(now_str) <- info["now"],
         {:ok, start_dt, _} <- DateTime.from_iso8601(start_str),
         {:ok, now_dt, _} <- DateTime.from_iso8601(now_str) do
      DateTime.diff(now_dt, start_dt, :second)
    else
      _ -> 0
    end
  end

  defp maybe_merge_jetstream_info(result, nil), do: Map.put(result, :jetstream_enabled, false)

  defp maybe_merge_jetstream_info(result, info) do
    Map.merge(result, %{
      jetstream_enabled: true,
      js_streams: info["streams"] || 0,
      js_consumers: info["consumers"] || 0,
      js_memory: info["memory"] || 0,
      js_storage: info["storage"] || 0
    })
  end

  defp check_database do
    try do
      case Hybridsocial.Repo.query("SELECT 1") do
        {:ok, _} ->
          # Match the shape of check_valkey/check_nats so the dashboard's
          # service panel can render the same header (version + uptime)
          # without special-casing the DB. `server_version` is "17.2"
          # not the long "PostgreSQL 17.2 on …" returned by version();
          # uptime comes from pg_postmaster_start_time().
          version =
            case Hybridsocial.Repo.query("SHOW server_version") do
              {:ok, %{rows: [[v]]}} -> v |> to_string() |> String.split(" ", parts: 2) |> hd()
              _ -> "unknown"
            end

          uptime =
            case Hybridsocial.Repo.query(
                   "SELECT EXTRACT(EPOCH FROM (now() - pg_postmaster_start_time()))::bigint"
                 ) do
              {:ok, %{rows: [[s]]}} when is_integer(s) -> s
              _ -> 0
            end

          %{status: "up", version: version, uptime_seconds: uptime}

        {:error, e} ->
          %{status: "down", error: Exception.message(e)}
      end
    rescue
      e -> %{status: "down", error: Exception.message(e)}
    end
  end

  # ── Verifications ────────────────────────────────────────────────────

  def list_verifications(conn, params) do
    with :ok <- require_permission(conn, "users.view") do
      opts = [
        status: params["status"],
        limit: clamp_limit(params["limit"]),
        offset: parse_int(params["offset"], 0)
      ]

      verifications = Hybridsocial.Premium.list_verifications(opts)

      json(conn, %{
        data: Enum.map(verifications, &serialize_verification/1)
      })
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # Verifying an account is a change to it, so it needs `users.manage`, like a
  # tier change, rather than the `users.view` that lists requests.
  def approve_verification(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      case Hybridsocial.Premium.approve_verification(id, admin_id) do
        {:ok, verification} ->
          Moderation.log(admin_id, "account.verified", "identity", verification.identity_id, %{
            verification_id: verification.id
          })

          notify_verification_outcome(verification, admin_id, :approved)

          json(conn, %{
            data: serialize_verification(Hybridsocial.Repo.preload(verification, :identity))
          })

        {:error, reason} ->
          verification_error(conn, reason)
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def reject_verification(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id
      reason = params["reason"]

      case Hybridsocial.Premium.reject_verification(id, admin_id, reason) do
        {:ok, verification} ->
          Moderation.log(
            admin_id,
            "verification.rejected",
            "identity",
            verification.identity_id,
            %{verification_id: verification.id}
          )

          notify_verification_outcome(verification, admin_id, :rejected)

          json(conn, %{
            data: serialize_verification(Hybridsocial.Repo.preload(verification, :identity))
          })

        {:error, reason} ->
          verification_error(conn, reason)
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc "POST /api/v1/admin/users/:id/verification - verify an account directly"
  def verify_user(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      case Hybridsocial.Premium.verify_identity(id, admin_id) do
        {:ok, identity} ->
          Moderation.log(admin_id, "account.verified", "identity", id, %{})
          json(conn, %{data: serialize_account(identity)})

        {:error, reason} ->
          verification_error(conn, reason)
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  DELETE /api/v1/admin/users/:id/verification - remove staff verification. With
  a reason, the owner gets a takedown notice they can appeal.
  """
  def unverify_user(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      case Hybridsocial.Premium.revoke_verification(id) do
        {:ok, identity} ->
          Moderation.log(admin_id, "account.unverified", "identity", id, %{})
          Moderation.open_verification_takedown(id, admin_id, params["reason"])
          json(conn, %{data: serialize_account(identity)})

        {:error, reason} ->
          verification_error(conn, reason)
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp verification_error(conn, :not_found),
    do: conn |> put_status(:not_found) |> json(%{error: "verification.not_found"})

  defp verification_error(conn, :not_pending),
    do: conn |> put_status(:conflict) |> json(%{error: "verification.not_pending"})

  defp verification_error(conn, :not_verified),
    do: conn |> put_status(:conflict) |> json(%{error: "verification.not_verified"})

  defp verification_error(conn, _reason),
    do: conn |> put_status(:unprocessable_entity) |> json(%{error: "verification.failed"})

  defp serialize_verification(verification) do
    # A NotLoaded association is truthy, so guard against it explicitly —
    # otherwise `if(identity, ...)` passes and `identity.id` raises KeyError.
    identity =
      case verification.identity do
        %Ecto.Association.NotLoaded{} -> nil
        loaded -> loaded
      end

    %{
      id: verification.id,
      type: verification.type,
      status: verification.status,
      metadata: verification.metadata,
      rejection_reason: verification.rejection_reason,
      verified_at: verification.verified_at,
      vouch_count:
        if(verification.type == "peer_vouch",
          do: Hybridsocial.Premium.vouch_count(verification.id),
          else: 0
        ),
      created_at: verification.inserted_at,
      account:
        if(identity,
          do: %{
            id: identity.id,
            handle: identity.handle,
            display_name: identity.display_name,
            avatar_url: HybridsocialWeb.Helpers.Account.remote_image(identity.avatar_url)
          }
        )
    }
  end

  # ── Email ────────────────────────────────────────────────────────────

  def get_email_config(conn, _params) do
    with :ok <- require_permission(conn, "settings.view") do
      {env_override, env_provider} = email_env_override()

      config = %{
        # When the server environment sets the transport (RESEND_API_KEY
        # / SMTP_* in .env), the Mailer adapter is resolved from that at
        # boot and the DB provider is ignored — so report the *effective*
        # provider, not the stale DB value that made the panel look like
        # SMTP was in use.
        provider:
          if(env_override,
            do: env_provider,
            else: Hybridsocial.Config.get("email_provider", "smtp")
          ),
        from_address: Hybridsocial.Config.get("email_from_address", ""),
        smtp_host: Hybridsocial.Config.get("email_smtp_host", ""),
        smtp_port: Hybridsocial.Config.get("email_smtp_port", 587),
        smtp_username: Hybridsocial.Config.get("email_smtp_username", ""),
        smtp_ssl: Hybridsocial.Config.get("email_smtp_ssl", true),
        resend_api_key: mask_secret(Hybridsocial.Config.get("email_resend_api_key", "")),
        # Tells the admin UI to lock the provider + connection fields and
        # explain that the transport is managed by the environment.
        env_override: env_override,
        env_provider: env_provider
      }

      json(conn, config)
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def update_email_config(conn, params) do
    with :ok <- require_permission(conn, "settings.manage") do
      {env_override, _} = email_env_override()

      # The From address is always used (it's the From header on every
      # message, including through Resend), so it stays editable.
      if params["from_address"],
        do: Hybridsocial.Config.set("email_from_address", params["from_address"])

      # Provider + connection settings are managed by the server
      # environment when RESEND_API_KEY / SMTP_* are set — the Mailer
      # adapter is resolved from those at boot and these DB values are
      # ignored. Refuse to persist them so the panel can't imply a change
      # that would have no effect (the backend is authoritative here).
      unless env_override do
        if params["provider"], do: Hybridsocial.Config.set("email_provider", params["provider"])

        if params["smtp_host"],
          do: Hybridsocial.Config.set("email_smtp_host", params["smtp_host"])

        if params["smtp_port"],
          do: Hybridsocial.Config.set("email_smtp_port", params["smtp_port"])

        if params["smtp_username"],
          do: Hybridsocial.Config.set("email_smtp_username", params["smtp_username"])

        if Map.has_key?(params, "smtp_ssl"),
          do: Hybridsocial.Config.set("email_smtp_ssl", params["smtp_ssl"])

        if params["resend_api_key"] && !String.contains?(params["resend_api_key"] || "", "****"),
          do: Hybridsocial.Config.set("email_resend_api_key", params["resend_api_key"])
      end

      get_email_config(conn, %{})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def get_translation_config(conn, _params) do
    with :ok <- require_permission(conn, "settings.manage") do
      json(conn, %{
        # "none" disables the per-post Translate action entirely.
        backend: Hybridsocial.Config.get("translation_backend", "none"),
        api_url: Hybridsocial.Config.get("translation_api_url", "https://libretranslate.com"),
        api_key: mask_secret(Hybridsocial.Config.get("translation_api_key", ""))
      })
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def update_translation_config(conn, params) do
    with :ok <- require_permission(conn, "settings.manage") do
      if params["backend"], do: Hybridsocial.Config.set("translation_backend", params["backend"])
      if params["api_url"], do: Hybridsocial.Config.set("translation_api_url", params["api_url"])

      # A masked value (contains "****") means the admin left the stored key
      # untouched — don't overwrite the real secret with the mask.
      if params["api_key"] && !String.contains?(params["api_key"] || "", "****"),
        do: Hybridsocial.Config.set("translation_api_key", params["api_key"])

      get_translation_config(conn, %{})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # Detects whether the mail transport is pinned by the server
  # environment. `runtime.exs` resolves the Swoosh adapter from these at
  # boot (Resend takes precedence over SMTP), so when either is set the
  # DB-backed provider/connection settings are inert.
  defp email_env_override do
    cond do
      (System.get_env("RESEND_API_KEY") || "") != "" -> {true, "resend"}
      (System.get_env("SMTP_HOST") || "") != "" -> {true, "smtp"}
      true -> {false, nil}
    end
  end

  def send_test_email(conn, %{"to" => to}) do
    with :ok <- require_permission(conn, "settings.manage") do
      case Hybridsocial.Mailer.send_test(to) do
        {:ok, _} ->
          json(conn, %{status: "sent"})

        {:error, reason} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "email.send_failed", details: inspect(reason)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def send_test_email(conn, _),
    do: conn |> put_status(:bad_request) |> json(%{error: "email.to_required"})

  @doc "Pushes a test notification to the caller's own devices."
  def send_test_push(conn, _params) do
    with :ok <- require_permission(conn, "settings.manage") do
      if Hybridsocial.Push.Delivery.enabled?(),
        do:
          json(conn, %{
            devices: Hybridsocial.Notifications.send_test_push(conn.assigns.current_identity.id)
          }),
        else: conn |> put_status(:unprocessable_entity) |> json(%{error: "push.disabled"})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp mask_secret(nil), do: ""
  defp mask_secret(""), do: ""

  defp mask_secret(s) when is_binary(s) and byte_size(s) > 8,
    do: String.slice(s, 0, 4) <> "****" <> String.slice(s, -4, 4)

  defp mask_secret(_), do: "****"

  # ── Theme ────────────────────────────────────────────────────────────

  @theme_keys ~w(
    mode
    color_primary color_primary_hover color_primary_soft color_primary_contrast
    color_secondary color_accent color_success color_warning color_danger color_info
    color_bg color_bg_wash color_surface color_border color_text color_text_secondary color_text_link
    gradient_start gradient_end gradient_direction border_radius density font_family
    logo_url favicon_url
    dark_color_primary dark_color_primary_hover dark_color_primary_soft dark_color_primary_contrast
    dark_color_secondary dark_color_accent dark_color_success dark_color_warning dark_color_danger dark_color_info
    dark_color_bg dark_color_bg_wash dark_color_surface dark_color_border dark_color_text dark_color_text_secondary dark_color_text_link
    dark_gradient_start dark_gradient_end dark_gradient_direction
    dark_logo_url
  )

  def get_theme(conn, _params) do
    with :ok <- require_permission(conn, "theme.manage") do
      theme =
        Map.new(@theme_keys, fn key ->
          {key, Hybridsocial.Config.get("theme_#{key}")}
        end)
        |> Map.put("instance_name", Hybridsocial.Config.get("instance_name", "HybridSocial"))
        |> Map.put("instance_description", Hybridsocial.Config.get("instance_description", ""))
        # Social-card image used by /og tags on crawler requests.
        # Predates the theme_* prefix, so we keep the old key name
        # (`instance_og_image`) and just expose it here.
        |> Map.put("og_image_url", Hybridsocial.Config.get("instance_og_image"))

      json(conn, theme)
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def update_theme(conn, params) do
    with :ok <- require_permission(conn, "theme.manage") do
      for key <- @theme_keys, Map.has_key?(params, key) do
        Hybridsocial.Config.set("theme_#{key}", params[key])
      end

      # instance_name, instance_description, and the OG image live
      # outside the theme_ prefix.
      if params["instance_name"],
        do: Hybridsocial.Config.set("instance_name", params["instance_name"])

      if params["instance_description"],
        do: Hybridsocial.Config.set("instance_description", params["instance_description"])

      if Map.has_key?(params, "og_image_url"),
        do: Hybridsocial.Config.set("instance_og_image", params["og_image_url"])

      get_theme(conn, %{})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def upload_logo(conn, %{"file" => %Plug.Upload{} = upload} = params) do
    with :ok <- require_permission(conn, "theme.manage") do
      # variant=dark stores a separate logo used when the theme resolves
      # to dark; anything else is the default (light) logo.
      key = if params["variant"] == "dark", do: "theme_dark_logo_url", else: "theme_logo_url"

      case Hybridsocial.Media.upload(conn.assigns.current_identity.id, upload, nil) do
        {:ok, media} ->
          url = Hybridsocial.Media.media_url(media)
          Hybridsocial.Config.set(key, url)

          # Auto-derive an email-safe PNG from the (light) logo — email clients
          # don't render SVG. Keeps branding per-instance with no hardcoded
          # asset; best-effort, non-fatal (emails fall back to text).
          if key == "theme_logo_url", do: set_email_logo(upload)

          json(conn, %{url: url})

        {:error, reason} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "upload.failed", details: inspect(reason)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def upload_logo(conn, _),
    do: conn |> put_status(:bad_request) |> json(%{error: "file_required"})

  defp set_email_logo(upload) do
    case Hybridsocial.Media.EmailLogo.derive(upload) do
      {:ok, url} -> Hybridsocial.Config.set("email_logo_url", url)
      _ -> :ok
    end
  end

  def upload_favicon(conn, %{"file" => %Plug.Upload{} = upload}) do
    with :ok <- require_permission(conn, "theme.manage") do
      case Hybridsocial.Media.upload(conn.assigns.current_identity.id, upload, nil) do
        {:ok, media} ->
          url = Hybridsocial.Media.media_url(media)
          Hybridsocial.Config.set("theme_favicon_url", url)

          # Derive the installed-app icons (manifest + iOS) from it. Best-effort
          # and non-fatal: an unusable source (a small raster) keeps the default
          # icons, and `AppIcons.icons/0` ignores anything derived from an older
          # favicon.
          app_icons? = match?({:ok, _}, Hybridsocial.Media.AppIcons.derive(upload, url))

          json(conn, %{url: url, app_icons: app_icons?})

        {:error, reason} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "upload.failed", details: inspect(reason)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def upload_favicon(conn, _),
    do: conn |> put_status(:bad_request) |> json(%{error: "file_required"})

  def upload_og_image(conn, %{"file" => %Plug.Upload{} = upload}) do
    with :ok <- require_permission(conn, "theme.manage") do
      case Hybridsocial.Media.upload(conn.assigns.current_identity.id, upload, nil) do
        {:ok, media} ->
          url = Hybridsocial.Media.media_url(media)
          Hybridsocial.Config.set("instance_og_image", url)
          # Store the real dimensions so og:image:width/height reflect the
          # actual upload instead of an assumed size.
          Hybridsocial.Config.set("instance_og_image_width", media.width)
          Hybridsocial.Config.set("instance_og_image_height", media.height)
          json(conn, %{url: url})

        {:error, reason} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "upload.failed", details: inspect(reason)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def upload_og_image(conn, _),
    do: conn |> put_status(:bad_request) |> json(%{error: "file_required"})

  # ── Instance Settings ────────────────────────────────────────────────

  # Keys intentionally hidden from GET /admin/settings. Secrets (vapid,
  # email creds, etc.) have their own dedicated admin UIs; theme_* keys
  # belong to /admin/theme and would swamp this page with color pickers
  # if included here.
  @hidden_settings ~w(vapid_public_key vapid_private_key instance_rules email_provider email_from_address email_smtp_host email_smtp_port email_smtp_username email_smtp_ssl email_resend_api_key turnstile_secret_key hcaptcha_secret_key recaptcha_secret_key)

  defp hidden_setting?(%{key: key} = _setting) do
    key in @hidden_settings or String.starts_with?(key, "theme_")
  end

  @doc """
  Returns the resolved tier-limits map: every tier × every limit, with
  any DB-backed override applied on top of the TierLimits defaults.
  Lets the admin Verification Tiers page pre-fill defaults instead of
  rendering empty fields when the operator hasn't customised them yet.
  """
  def tier_settings(conn, _params) do
    with :ok <- require_permission(conn, "settings.view") do
      defaults = Hybridsocial.Premium.TierLimits.defaults()
      tier_keys = Map.keys(defaults)

      values =
        Enum.flat_map(tier_keys, fn tier ->
          limits = Map.fetch!(defaults, tier)

          # The display name for each tier lives at tier_<tier>_name and
          # is operator-editable independent of the per-limit values.
          name_value =
            Hybridsocial.Config.get(
              "tier_#{tier}_name",
              Hybridsocial.Premium.TierLimits.tier_name(tier)
            )

          name_row = [%{key: "tier_#{tier}_name", value: to_string(name_value)}]

          limit_rows =
            Enum.map(limits, fn {limit_key, default_value} ->
              key = "tier_#{tier}_#{limit_key}"
              value = Hybridsocial.Config.get(key, default_value)
              %{key: key, value: stringify_setting_value(value)}
            end)

          name_row ++ limit_rows
        end)

      enabled = Hybridsocial.Config.get("tiers_enabled", false)
      payment = Hybridsocial.Config.get("tiers_payment_configured", false)

      json(conn, %{
        values:
          values ++
            [
              %{key: "tiers_enabled", value: stringify_setting_value(enabled)},
              %{key: "tiers_payment_configured", value: stringify_setting_value(payment)}
            ]
      })
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp stringify_setting_value(v) when is_boolean(v), do: to_string(v)
  defp stringify_setting_value(v) when is_integer(v) or is_float(v), do: to_string(v)
  defp stringify_setting_value(v) when is_binary(v), do: v
  defp stringify_setting_value(v), do: inspect(v)

  def list_settings(conn, _params) do
    with :ok <- require_permission(conn, "settings.view") do
      settings =
        Hybridsocial.Config.Setting
        |> Hybridsocial.Repo.all()
        |> Enum.reject(&hidden_setting?/1)
        |> Enum.map(&serialize_setting/1)

      json(conn, settings)
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # Writes are allowlisted and typed by `Config.Registry`. The batch is
  # validated as a whole first, so a bad entry can't leave half a form saved,
  # and every key's settings group must be one the actor may manage.
  def update_settings(conn, %{"settings" => settings_list}) when is_list(settings_list) do
    with {:ok, changes} <- cast_settings(settings_list),
         :ok <- require_group_permissions(conn, Enum.map(changes, &elem(&1, 0))) do
      admin_id = conn.assigns.current_identity.id
      ip = conn.remote_ip |> :inet.ntoa() |> to_string()

      updated =
        Enum.map(changes, fn {key, value} ->
          :ok = Hybridsocial.Config.set(key, value)

          # A secret's value must never reach the audit log.
          logged = if Registry.secret?(key), do: "[redacted]", else: value
          Moderation.log(admin_id, "settings.updated", "setting", key, %{value: logged}, ip)

          Hybridsocial.Config.Setting
          |> Hybridsocial.Repo.get(key)
          |> serialize_setting()
        end)

      json(conn, updated)
    else
      {:error, :invalid, errors} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "settings.invalid", errors: errors})

      {:error, perm} ->
        deny(conn, perm)
    end
  end

  def update_settings(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "settings.invalid_format"})
  end

  @doc """
  The settings catalog the admin panel renders its settings pages from: every
  registered setting grouped and sectioned, with its type, bounds, default,
  current value (secrets masked) and whether it is stored or defaulted.
  Settings edited on a dedicated page (`:page`) are left out.
  """
  def settings_schema(conn, _params) do
    with :ok <- require_permission(conn, "settings.view") do
      identity_id = conn.assigns.current_identity.id

      stored =
        Hybridsocial.Config.Setting
        |> Hybridsocial.Repo.all()
        |> Map.new(&{&1.key, stored_value(&1.value)})

      entries =
        Registry.entries()
        |> Enum.reject(&Map.has_key?(&1, :page))
        |> Enum.group_by(& &1.group)

      groups =
        for {group, permission} <- Registry.groups() do
          sections =
            entries
            |> Map.get(group, [])
            |> Enum.chunk_by(& &1.section)
            |> Enum.map(fn [first | _] = rows ->
              %{id: first.section, settings: Enum.map(rows, &schema_entry(&1, stored))}
            end)

          %{
            id: group,
            permission: permission,
            can_manage: RBAC.has_permission?(identity_id, permission),
            sections: sections
          }
        end

      json(conn, %{groups: groups})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc "Reset a setting to its default by deleting the stored value."
  def reset_setting(conn, %{"key" => key}) do
    case Registry.fetch(key) do
      nil ->
        conn |> put_status(:not_found) |> json(%{error: "settings.unknown_key"})

      _entry ->
        with :ok <- require_group_permissions(conn, [key]) do
          :ok = Hybridsocial.Config.delete(key)

          ip = conn.remote_ip |> :inet.ntoa() |> to_string()

          Moderation.log(
            conn.assigns.current_identity.id,
            "settings.reset",
            "setting",
            key,
            %{},
            ip
          )

          send_resp(conn, :no_content, "")
        else
          {:error, perm} -> deny(conn, perm)
        end
    end
  end

  defp require_group_permissions(conn, keys) do
    keys
    |> Enum.map(fn key -> Registry.permission_for(Registry.fetch(key).group) end)
    |> Enum.uniq()
    |> Enum.find_value(:ok, fn permission ->
      case require_permission(conn, permission) do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp schema_entry(entry, stored) do
    {type, options} =
      case entry.type do
        {:enum, values} -> {"enum", values}
        {:multi_enum, values} -> {"multi_enum", values}
        type -> {Atom.to_string(type), nil}
      end

    secret? = Map.get(entry, :secret, false)
    raw = Map.get(stored, entry.key)
    stored? = Map.has_key?(stored, entry.key)

    %{
      key: entry.key,
      section: entry.section,
      type: type,
      options: options,
      default: if(secret?, do: nil, else: entry.default),
      # The effective value: what's stored, or the default readers fall back to.
      value: effective_value(entry, secret?, stored?, raw),
      stored: stored?,
      set: if(secret?, do: raw not in [nil, ""], else: nil),
      secret: secret?,
      advanced: Map.get(entry, :advanced, false),
      multiline: Map.get(entry, :multiline, false),
      nullable: Map.get(entry, :nullable, false),
      min: Map.get(entry, :min),
      max: Map.get(entry, :max),
      max_length: Map.get(entry, :max_length),
      unit: Map.get(entry, :unit),
      visible_when: visible_when(entry)
    }
  end

  defp effective_value(_entry, true = _secret?, _stored?, _raw), do: nil

  defp effective_value(entry, _secret?, true = _stored?, raw),
    do: Registry.normalize(entry.key, raw)

  defp effective_value(entry, _secret?, _stored?, _raw), do: entry.default

  defp visible_when(%{visible_when: {key, value}}), do: %{key: key, value: value}
  defp visible_when(_), do: nil

  defp cast_settings(settings_list) do
    {changes, errors} =
      Enum.reduce(settings_list, {[], []}, fn
        %{"key" => key, "value" => value}, {ok, bad} when is_binary(key) ->
          case Registry.cast(key, value) do
            {:ok, cast} -> {[{key, cast} | ok], bad}
            {:error, reason} -> {ok, [%{key: key, error: Atom.to_string(reason)} | bad]}
          end

        _entry, {ok, bad} ->
          {ok, [%{key: nil, error: "malformed_entry"} | bad]}
      end)

    case errors do
      [] -> {:ok, Enum.reverse(changes)}
      _ -> {:error, :invalid, Enum.reverse(errors)}
    end
  end

  # Secrets are write-only: the response says whether one is set, never what
  # it is. Everything else reads back typed, so `false` stays `false`.
  defp serialize_setting(%Hybridsocial.Config.Setting{} = s) do
    raw = stored_value(s.value)

    base = %{key: s.key, type: s.type, category: s.category, description: s.description}

    if Registry.secret?(s.key) do
      Map.merge(base, %{value: nil, secret: true, set: raw not in [nil, ""]})
    else
      Map.put(base, :value, Registry.normalize(s.key, raw))
    end
  end

  defp stored_value(%{"value" => value}), do: value
  defp stored_value(value), do: value

  # ── Instance Rules ──────────────────────────────────────────────────

  def list_rules(conn, _params) do
    with :ok <- require_permission(conn, "settings.view") do
      rules = Hybridsocial.Instance.stored_rules()

      json(
        conn,
        rules |> Enum.with_index() |> Enum.map(fn {rule, i} -> Map.put(rule, "id", i) end)
      )
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_rule(conn, params) do
    with :ok <- require_permission(conn, "settings.manage"),
         {:ok, rule} <- Hybridsocial.Instance.change_rule(params) do
      rules = Hybridsocial.Instance.stored_rules()
      Hybridsocial.Config.set("instance_rules", rules ++ [rule])

      json(conn, Map.put(rule, "id", length(rules)))
    else
      {:error, :invalid_rule} -> invalid_rule(conn)
      {:error, perm} -> deny(conn, perm)
    end
  end

  def update_rule(conn, %{"index" => index_str} = params) do
    with :ok <- require_permission(conn, "settings.manage") do
      index = String.to_integer(index_str)
      rules = Hybridsocial.Instance.stored_rules()

      if index >= 0 and index < length(rules) do
        case rules |> Enum.at(index) |> Hybridsocial.Instance.change_rule(params) do
          {:ok, rule} ->
            Hybridsocial.Config.set("instance_rules", List.replace_at(rules, index, rule))
            json(conn, Map.put(rule, "id", index))

          {:error, :invalid_rule} ->
            invalid_rule(conn)
        end
      else
        conn |> put_status(:not_found) |> json(%{error: "rule.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_rule(conn, %{"index" => index_str}) do
    with :ok <- require_permission(conn, "settings.manage") do
      index = String.to_integer(index_str)
      rules = Hybridsocial.Instance.stored_rules()

      if index >= 0 and index < length(rules) do
        rules = List.delete_at(rules, index)
        Hybridsocial.Config.set("instance_rules", rules)

        json(conn, %{status: "ok"})
      else
        conn |> put_status(:not_found) |> json(%{error: "rule.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp invalid_rule(conn),
    do: conn |> put_status(:unprocessable_entity) |> json(%{error: "rule.invalid"})

  # ── Announcements ───────────────────────────────────────────────────

  alias Hybridsocial.Admin.Announcement

  def list_announcements(conn, _params) do
    with :ok <- require_permission(conn, "settings.view") do
      announcements = Announcement.list_all()
      json(conn, Enum.map(announcements, &serialize_announcement/1))
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_announcement(conn, params) do
    with :ok <- require_permission(conn, "settings.manage") do
      admin_id = conn.assigns.current_identity.id
      attrs = Map.put(params, "created_by", admin_id)

      case Announcement.create(attrs) do
        {:ok, ann} ->
          Moderation.log(admin_id, "announcement.created", "announcement", ann.id, %{
            content: String.slice(ann.content || "", 0, 80)
          })

          conn |> put_status(:created) |> json(serialize_announcement(ann))

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def update_announcement(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "settings.manage") do
      admin_id = conn.assigns.current_identity.id

      case Announcement.update(id, params) do
        {:ok, ann} ->
          Moderation.log(admin_id, "announcement.updated", "announcement", ann.id, %{
            content: String.slice(ann.content || "", 0, 80)
          })

          json(conn, serialize_announcement(ann))

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "announcement.not_found"})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_announcement(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "settings.manage") do
      admin_id = conn.assigns.current_identity.id

      case Announcement.delete(id) do
        {:ok, _} ->
          Moderation.log(admin_id, "announcement.deleted", "announcement", id, %{})
          json(conn, %{status: "ok"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "announcement.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp serialize_announcement(ann) do
    %{
      id: ann.id,
      content: ann.content,
      starts_at: ann.starts_at,
      ends_at: ann.ends_at,
      published: ann.published,
      created_at: ann.inserted_at,
      updated_at: ann.updated_at
    }
  end

  # ── Reports ──────────────────────────────────────────────────────────

  # GET /api/v1/admin/reports/group_overview
  #
  # Metadata only: how many open group-tier reports each group is holding and
  # how old the oldest is. Deliberately no contents — this exists so staff can
  # notice a group sitting on complaints (the capture case) without reading
  # every group's internal business by default.
  def group_report_overview(conn, params) do
    with :ok <- require_permission(conn, "reports.view") do
      rows = Moderation.group_report_overview(limit: clamp_limit(params["limit"]))

      conn
      |> put_status(:ok)
      |> json(%{
        data: rows,
        escalation_hours: Moderation.group_report_escalation_hours()
      })
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def list_reports(conn, params) do
    with :ok <- require_permission(conn, "reports.view") do
      opts = [
        status: params["status"],
        limit: clamp_limit(params["limit"]),
        offset: parse_int(params["offset"], 0)
      ]

      reports = Moderation.list_reports(opts)

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(reports, &serialize_report/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def show_report(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "reports.view") do
      case Moderation.get_report(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "report.not_found"})

        report ->
          conn |> put_status(:ok) |> json(%{data: serialize_report_detail(report)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def resolve_report(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "reports.manage") do
      moderator_id = conn.assigns.current_identity.id
      action_taken = params["action_taken"] || "resolved"

      case Moderation.resolve_report(id, moderator_id, action_taken) do
        {:ok, report} ->
          # The audit entry is written by Moderation.resolve_report/3 in the
          # same transaction; logging here too recorded every action twice.
          Moderation.fire_webhook("report.resolved", %{
            id: report.id,
            moderator_id: moderator_id,
            action_taken: action_taken
          })

          conn |> put_status(:ok) |> json(%{data: serialize_report(report)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "report.not_found"})

        {:error, :already_closed} ->
          conn |> put_status(:conflict) |> json(%{error: "report.already_closed"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "report.resolve_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def dismiss_report(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "reports.manage") do
      moderator_id = conn.assigns.current_identity.id

      case Moderation.dismiss_report(id, moderator_id) do
        {:ok, report} ->
          Moderation.fire_webhook("report.resolved", %{
            id: report.id,
            moderator_id: moderator_id,
            action_taken: "dismissed"
          })

          conn |> put_status(:ok) |> json(%{data: serialize_report(report)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "report.not_found"})

        {:error, :already_closed} ->
          conn |> put_status(:conflict) |> json(%{error: "report.already_closed"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "report.dismiss_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def assign_report(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "reports.assign") do
      admin_id = conn.assigns.current_identity.id
      moderator_id = params["moderator_id"] || admin_id

      case Moderation.assign_report(id, moderator_id) do
        {:ok, report} ->
          Moderation.log(admin_id, "report.assigned", "report", report.id, %{
            moderator_id: moderator_id
          })

          conn |> put_status(:ok) |> json(%{data: serialize_report(report)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "report.not_found"})

        {:error, :already_closed} ->
          conn |> put_status(:conflict) |> json(%{error: "report.already_closed"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "report.assign_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Audit Log ────────────────────────────────────────────────────────

  def audit_log(conn, params) do
    with :ok <- require_permission(conn, "audit_log.view") do
      opts = [
        action: params["action"],
        actor_id: params["actor_id"],
        limit: clamp_limit(params["limit"]),
        offset: parse_int(params["offset"], 0)
      ]

      entries = Moderation.list_audit_log(opts)

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(entries, &serialize_audit_entry/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Accounts ─────────────────────────────────────────────────────────

  def list_accounts(conn, params) do
    with :ok <- require_permission(conn, "users.view") do
      limit = clamp_limit(params["limit"])
      offset = parse_account_offset(params["offset"])

      opts =
        [
          limit: limit,
          offset: offset,
          search: params["search"],
          status: params["status"],
          email: params["email"],
          sort: params["sort"],
          dir: params["dir"]
        ]
        |> maybe_put_account_location(params["local"])
        |> maybe_put_identity_type(params["type"])

      case account_id_filter(params["id"]) do
        :invalid ->
          json(conn, %{data: [], total: 0, limit: limit, offset: offset})

        id ->
          {accounts, total} = Accounts.list_identities_page(Keyword.put(opts, :id, id))

          conn
          |> put_status(:ok)
          |> json(%{
            data: Enum.map(accounts, &serialize_account/1),
            total: total,
            limit: limit,
            offset: offset
          })
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp parse_account_offset(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} when n > 0 -> n
      _ -> 0
    end
  end

  defp parse_account_offset(_value), do: 0

  defp maybe_put_account_location(opts, "true"), do: Keyword.put(opts, :local, true)
  defp maybe_put_account_location(opts, "false"), do: Keyword.put(opts, :local, false)
  defp maybe_put_account_location(opts, _value), do: opts

  defp account_id_filter(id) when id in [nil, ""], do: nil

  defp account_id_filter(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> :invalid
    end
  end

  # Pages and groups are Identity rows, so they were always in this list —
  # just indistinguishable from users with no way to isolate them. This is
  # what makes them findable (#167).
  #
  # The API calls an organization identity a "page" (see
  # `Helpers.Account.api_type/1`), so the filter speaks the API's language and
  # translates at the boundary rather than leaking the storage name to admins.
  # Anything unrecognised is ignored rather than erroring — a bad filter
  # showing everything is friendlier than a 422, and can't be used to probe.
  defp maybe_put_identity_type(opts, "page"), do: Keyword.put(opts, :type, "organization")

  defp maybe_put_identity_type(opts, type) when type in ~w(user bot group organization),
    do: Keyword.put(opts, :type, type)

  defp maybe_put_identity_type(opts, _type), do: opts

  # GET /api/v1/admin/users/:id/followers
  #
  # Who follows this account. Works for any identity, which is the point —
  # a page's or group's followers were visible only as a count with no way
  # to see or act on them (#167 item 2).
  def account_followers(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.view") do
      followers =
        Hybridsocial.Social.followers(id,
          limit: clamp_limit(params["limit"]),
          offset: parse_int(params["offset"], 0)
        )

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(followers, &serialize_account/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # DELETE /api/v1/admin/users/:id/followers/:follower_id
  #
  # Severs a follow. `users.moderate` rather than `users.view`: forcibly
  # removing a follower is a moderation action (the usual case is cutting a
  # harasser off from someone's posts), not an administrative read.
  #
  # Delegates to `Social.unfollow/2`, so a remote follower also gets an
  # Undo{Follow} federated to them — otherwise their instance would keep
  # showing the follow and keep delivering our posts to them.
  def remove_account_follower(conn, %{"id" => id, "follower_id" => follower_id}) do
    with :ok <- require_permission(conn, "users.moderate") do
      :ok = Hybridsocial.Social.unfollow(follower_id, id)

      Moderation.log(
        conn.assigns.current_identity.id,
        "account.remove_follower",
        "account",
        id,
        %{"follower_id" => follower_id},
        conn.remote_ip |> :inet.ntoa() |> to_string()
      )

      conn |> put_status(:ok) |> json(%{message: "follower.removed"})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # GET /api/v1/admin/users/:id/group_members
  #
  # Members of a group, addressed by the group's **actor identity** id —
  # which is what the admin account views hold. A group has two ids and the
  # `groups` row id isn't reachable from here, hence
  # `Groups.get_group_by_identity/1`.
  #
  # Read-only on purpose: changing a member's role is in-group governance,
  # which per the project's permission model instance staff deliberately do
  # not get. Staff moderate the group as an entity (suspend / silence /
  # take down); they don't run it.
  def account_group_members(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.view") do
      case Hybridsocial.Groups.get_group_by_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "group.not_found"})

        group ->
          members =
            Hybridsocial.Groups.get_members(group.id, limit: clamp_limit(params["limit"]))

          conn
          |> put_status(:ok)
          |> json(%{
            data:
              Enum.map(members, fn m ->
                %{
                  id: m.id,
                  role: m.role,
                  status: m.status,
                  joined_at: m.inserted_at,
                  account: m.identity && serialize_account(m.identity)
                }
              end)
          })
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def account_action(conn, %{"id" => id, "action" => action} = params) do
    required =
      case action do
        "suspend" -> "users.suspend"
        "unsuspend" -> "users.suspend"
        "silence" -> "users.moderate"
        "unsilence" -> "users.moderate"
        "shadow_ban" -> "users.moderate"
        "unshadow_ban" -> "users.moderate"
        "force_sensitive" -> "users.moderate"
        "unforce_sensitive" -> "users.moderate"
        "revoke_all_sessions" -> "users.moderate"
        "warn" -> "users.warn"
        "update" -> "users.edit"
        _ -> "users.view"
      end

    with :ok <- require_permission(conn, required),
         :ok <- require_power_over(conn, id) do
      admin_id = conn.assigns.current_identity.id

      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity ->
          handle_account_action(conn, identity, action, admin_id, params)
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  Permanently deletes a local account and purges its content (posts,
  replies, owned media incl. storage blobs). DMs are kept but dropped
  when every other participant is also deleted. The identity is
  soft-deleted so DM history renders as "Deleted User".
  """
  def delete_account(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.delete"),
         :ok <- require_power_over(conn, id) do
      admin_id = conn.assigns.current_identity.id

      if id == admin_id do
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "account.cannot_delete_self"})
      else
        case Accounts.get_identity(id) do
          nil ->
            conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

          identity ->
            case Hybridsocial.Accounts.AccountDeletion.delete_account(identity) do
              {:ok, summary} ->
                Moderation.log(admin_id, "account.deleted", "identity", identity.id, summary)

                Moderation.fire_webhook("user.deleted", %{
                  id: identity.id,
                  handle: identity.handle,
                  admin_id: admin_id
                })

                conn |> put_status(:ok) |> json(%{status: "ok", data: summary})

              {:error, _} ->
                conn
                |> put_status(:unprocessable_entity)
                |> json(%{error: "account.action_failed"})
            end
        end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp handle_account_action(conn, identity, "suspend", admin_id, _params) do
    case Hybridsocial.Accounts.suspend_identity(identity) do
      {:ok, updated} ->
        Moderation.log(admin_id, "account.suspended", "identity", identity.id, %{})

        Moderation.fire_webhook("user.suspended", %{
          id: identity.id,
          handle: identity.handle,
          admin_id: admin_id
        })

        conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})

      {:error, _} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.action_failed"})
    end
  end

  defp handle_account_action(conn, identity, "unsuspend", admin_id, _params) do
    case Hybridsocial.Accounts.unsuspend_identity(identity) do
      {:ok, updated} ->
        Moderation.log(admin_id, "account.unsuspended", "identity", identity.id, %{})

        Moderation.fire_webhook("user.unsuspended", %{
          id: identity.id,
          handle: identity.handle,
          admin_id: admin_id
        })

        conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})

      {:error, _} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.action_failed"})
    end
  end

  defp handle_account_action(conn, identity, "warn", admin_id, params) do
    Moderation.log(admin_id, "account.warned", "identity", identity.id, %{
      reason: params["reason"] || ""
    })

    conn
    |> put_status(:ok)
    |> json(%{data: serialize_account(identity), message: "account.warned"})
  end

  defp handle_account_action(conn, identity, "update", admin_id, params) do
    update_attrs =
      Map.take(params, ["display_name", "bio", "avatar_url", "header_url", "verification_tier"])

    case Accounts.admin_update_identity(identity, update_attrs) do
      {:ok, updated} ->
        Moderation.log(admin_id, "account.updated", "identity", identity.id, update_attrs)
        conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation.failed", details: format_errors(changeset)})
    end
  end

  defp handle_account_action(conn, identity, "silence", admin_id, params) do
    silence_attrs = %{
      "silenced_until" => params["silenced_until"],
      "silence_reason" => params["reason"]
    }

    case Accounts.silence_identity(identity, silence_attrs) do
      {:ok, updated} ->
        Moderation.log(admin_id, "account.silenced", "identity", identity.id, %{
          reason: params["reason"] || "",
          silenced_until: params["silenced_until"]
        })

        conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})

      {:error, _} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.action_failed"})
    end
  end

  defp handle_account_action(conn, identity, "unsilence", admin_id, params) do
    case Accounts.unsilence_identity(identity) do
      {:ok, updated} ->
        Moderation.log(admin_id, "account.unsilenced", "identity", identity.id, %{
          reason: params["reason"] || ""
        })

        conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})

      {:error, _} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.action_failed"})
    end
  end

  defp handle_account_action(conn, identity, "shadow_ban", admin_id, params) do
    case Accounts.shadow_ban_identity(identity) do
      {:ok, updated} ->
        Moderation.log(admin_id, "account.shadow_banned", "identity", identity.id, %{
          reason: params["reason"] || ""
        })

        conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})

      {:error, _} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.action_failed"})
    end
  end

  defp handle_account_action(conn, identity, "unshadow_ban", admin_id, params) do
    case Accounts.unshadow_ban_identity(identity) do
      {:ok, updated} ->
        Moderation.log(admin_id, "account.unshadow_banned", "identity", identity.id, %{
          reason: params["reason"] || ""
        })

        conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})

      {:error, _} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.action_failed"})
    end
  end

  defp handle_account_action(conn, identity, "force_sensitive", admin_id, params) do
    case Accounts.force_sensitive_identity(identity) do
      {:ok, updated} ->
        Moderation.log(admin_id, "account.force_sensitive", "identity", identity.id, %{
          reason: params["reason"] || ""
        })

        conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})

      {:error, _} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.action_failed"})
    end
  end

  defp handle_account_action(conn, identity, "unforce_sensitive", admin_id, params) do
    case Accounts.unforce_sensitive_identity(identity) do
      {:ok, updated} ->
        Moderation.log(admin_id, "account.unforce_sensitive", "identity", identity.id, %{
          reason: params["reason"] || ""
        })

        conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})

      {:error, _} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.action_failed"})
    end
  end

  defp handle_account_action(conn, identity, "revoke_all_sessions", admin_id, params) do
    {count, _} = Accounts.admin_revoke_all_tokens(identity.id)

    Moderation.log(admin_id, "account.sessions_revoked", "identity", identity.id, %{
      reason: params["reason"] || "",
      revoked_count: count
    })

    conn
    |> put_status(:ok)
    |> json(%{
      data: serialize_account(identity),
      message: "account.sessions_revoked",
      revoked_count: count
    })
  end

  defp handle_account_action(conn, _identity, _action, _admin_id, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "account.invalid_action"})
  end

  # ── Content Filters ──────────────────────────────────────────────────

  def list_filters(conn, _params) do
    with :ok <- require_permission(conn, "content.filter_manage") do
      filters = Moderation.list_filters()

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(filters, &serialize_filter/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_filter(conn, params) do
    with :ok <- require_permission(conn, "content.filter_manage") do
      admin_id = conn.assigns.current_identity.id
      attrs = Map.put(params, "created_by", admin_id)

      case Moderation.create_filter(attrs) do
        {:ok, filter} ->
          Moderation.log(admin_id, "content_filter.created", "content_filter", filter.id, %{
            type: filter.type,
            pattern: filter.pattern,
            action: filter.action
          })

          conn |> put_status(:created) |> json(%{data: serialize_filter(filter)})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_filter(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.filter_manage") do
      admin_id = conn.assigns.current_identity.id

      case Moderation.delete_filter(id) do
        {:ok, _} ->
          Moderation.log(admin_id, "content_filter.deleted", "content_filter", id, %{})
          conn |> put_status(:ok) |> json(%{message: "filter.deleted"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "filter.not_found"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "filter.delete_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Banned Domains ───────────────────────────────────────────────────

  def list_banned_domains(conn, _params) do
    with :ok <- require_permission(conn, "federation.manage") do
      domains = Moderation.list_banned_domains()

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(domains, &serialize_banned_domain/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def ban_domain(conn, %{"domain" => domain, "type" => type} = params) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id
      reason = params["reason"]

      case Moderation.ban_domain(domain, type, reason, admin_id) do
        {:ok, banned_domain} ->
          conn |> put_status(:created) |> json(%{data: serialize_banned_domain(banned_domain)})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def unban_domain(conn, %{"domain" => domain}) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id

      case Moderation.unban_domain(domain, admin_id) do
        :ok ->
          conn |> put_status(:ok) |> json(%{message: "domain.unbanned"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "domain.not_found"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "domain.unban_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Relays ──────────────────────────────────────────────────────────

  alias Hybridsocial.Federation.Relays

  def list_relays(conn, _params) do
    with :ok <- require_permission(conn, "federation.relay_manage") do
      relays = Relays.list_relays()

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(relays, &serialize_relay/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def subscribe_relay(conn, %{"inbox_url" => inbox_url}) do
    with :ok <- require_permission(conn, "federation.relay_manage") do
      admin_id = conn.assigns.current_identity.id

      case Relays.subscribe_to_relay(inbox_url, admin_id) do
        {:ok, relay} ->
          Moderation.log(admin_id, "relay.subscribed", "relay", relay.id, %{inbox_url: inbox_url})
          conn |> put_status(:created) |> json(%{data: serialize_relay(relay)})

        {:error, %Ecto.Changeset{errors: errors} = changeset} ->
          # Unique constraint on inbox_url — the admin is trying to
          # add a relay that's already subscribed. Return a distinct
          # error code + the existing row so the UI can say something
          # useful instead of a generic validation failure.
          unique_inbox_conflict? =
            Enum.any?(errors, fn {field, {_, opts}} ->
              field == :inbox_url and Keyword.get(opts, :constraint) == :unique
            end)

          if unique_inbox_conflict? do
            existing =
              Hybridsocial.Repo.get_by(Hybridsocial.Federation.Relay, inbox_url: inbox_url)

            conn
            |> put_status(:conflict)
            |> json(%{
              error: "relay.already_subscribed",
              message: "This relay is already in your list.",
              data: existing && serialize_relay(existing)
            })
          else
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "validation.failed", details: format_errors(changeset)})
          end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def unsubscribe_relay(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "federation.relay_manage") do
      admin_id = conn.assigns.current_identity.id

      case Relays.unsubscribe_from_relay(id, admin_id) do
        {:ok, _} ->
          Moderation.log(admin_id, "relay.unsubscribed", "relay", id, %{})
          conn |> put_status(:ok) |> json(%{message: "relay.unsubscribed"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "relay.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Known Instances ──────────────────────────────────────────────────

  def list_known_instances(conn, _params) do
    import Ecto.Query

    with :ok <- require_permission(conn, "federation.view") do
      local_host = URI.parse(HybridsocialWeb.Endpoint.url()).host

      rows =
        Hybridsocial.Accounts.Identity
        |> where([i], not is_nil(i.ap_actor_url) and is_nil(i.deleted_at))
        |> select([i], %{
          domain: fragment("split_part(?, '/', 3)", i.ap_actor_url),
          user_count: count(i.id),
          last_activity_at: max(i.updated_at)
        })
        |> group_by([i], fragment("split_part(?, '/', 3)", i.ap_actor_url))
        |> order_by([i], desc: max(i.updated_at))
        |> Hybridsocial.Repo.all()
        |> Enum.reject(fn i -> i.domain == local_host end)

      domains = Enum.map(rows, & &1.domain)

      remote_instances =
        from(r in Hybridsocial.Federation.RemoteInstance, where: r.domain in ^domains)
        |> Hybridsocial.Repo.all()
        |> Map.new(&{&1.domain, &1})

      policies =
        from(p in Hybridsocial.Federation.InstancePolicy, where: p.domain in ^domains)
        |> Hybridsocial.Repo.all()
        |> Map.new(&{&1.domain, &1})

      instances =
        Enum.map(rows, fn row ->
          policy = Map.get(policies, row.domain)
          ri = Map.get(remote_instances, row.domain)

          # No NodeInfo cached for this peer yet — the DM routing
          # path seeds it lazily, but domains we only receive public
          # posts from may never have been probed. Kick off a
          # background fetch so the next page load shows the real
          # software; we don't block the response.
          if is_nil(ri) do
            Task.Supervisor.start_child(
              Hybridsocial.TaskSupervisor,
              fn -> Hybridsocial.Federation.NodeInfo.software_for(row.domain) end
            )
          end

          %{
            domain: row.domain,
            user_count: row.user_count,
            last_activity_at: row.last_activity_at,
            status: if(policy, do: policy.policy, else: "none"),
            software: ri && ri.software,
            software_version: ri && ri.version,
            delivery_disabled: not is_nil(ri && ri.delivery_disabled_at)
          }
        end)

      json(conn, %{data: instances})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Instance Policies ────────────────────────────────────────────────

  def list_instance_policies(conn, _params) do
    with :ok <- require_permission(conn, "federation.manage") do
      policies = Federation.list_instance_policies()

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(policies, &serialize_instance_policy/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_instance_policy(conn, %{"domain" => domain} = params) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id
      policy = params["policy_type"] || params["policy"]
      reason = params["reason"]

      case Federation.set_instance_policy(domain, policy, reason, admin_id) do
        {:ok, instance_policy} ->
          Moderation.log(admin_id, "instance_policy.created", "instance_policy", domain, %{
            domain: domain,
            policy: policy,
            reason: reason
          })

          if policy in ["block", "suspend"] do
            Moderation.fire_webhook("federation.instance_blocked", %{
              domain: domain,
              policy: policy,
              reason: reason,
              admin_id: admin_id
            })
          end

          conn
          |> put_status(:created)
          |> json(%{data: serialize_instance_policy(instance_policy)})

        {:error, %Ecto.Changeset{} = changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def update_instance_policy(conn, %{"id" => domain} = params) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id

      case Federation.get_instance_policy(domain) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "instance_policy.not_found"})

        _existing ->
          policy = params["policy_type"] || params["policy"]
          reason = params["reason"]

          case Federation.set_instance_policy(domain, policy, reason, admin_id) do
            {:ok, updated} ->
              Moderation.log(
                admin_id,
                "instance_policy.updated",
                "instance_policy",
                domain,
                %{
                  domain: domain,
                  policy: policy,
                  reason: reason
                }
              )

              conn |> put_status(:ok) |> json(%{data: serialize_instance_policy(updated)})

            {:error, %Ecto.Changeset{} = changeset} ->
              conn
              |> put_status(:unprocessable_entity)
              |> json(%{error: "validation.failed", details: format_errors(changeset)})
          end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_instance_policy(conn, %{"id" => domain}) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id

      case Federation.delete_instance_policy(domain) do
        {:ok, _} ->
          Moderation.log(admin_id, "instance_policy.deleted", "instance_policy", domain, %{
            domain: domain
          })

          conn |> put_status(:ok) |> json(%{message: "instance_policy.deleted"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "instance_policy.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Webhooks ────────────────────────────────────────────────────────

  def list_webhooks(conn, _params) do
    with :ok <- require_permission(conn, "settings.manage") do
      webhooks = Moderation.list_webhooks()

      conn
      |> put_status(:ok)
      |> json(%{
        data: Enum.map(webhooks, &serialize_webhook/1),
        known_events: Moderation.known_events()
      })
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def list_webhook_deliveries(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "settings.manage") do
      deliveries = Moderation.list_recent_deliveries(id)

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(deliveries, &serialize_webhook_delivery/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_webhook(conn, params) do
    with :ok <- require_permission(conn, "settings.manage") do
      admin_id = conn.assigns.current_identity.id
      attrs = Map.put(params, "created_by", admin_id)

      case Moderation.create_webhook(attrs) do
        {:ok, webhook} ->
          Moderation.log(admin_id, "webhook.created", "webhook", webhook.id, %{
            url: webhook.url,
            events: webhook.events
          })

          conn |> put_status(:created) |> json(%{data: serialize_webhook(webhook)})

        {:error, %Ecto.Changeset{} = changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def update_webhook(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "settings.manage") do
      admin_id = conn.assigns.current_identity.id
      attrs = Map.drop(params, ["id"])

      case Moderation.update_webhook(id, attrs) do
        {:ok, webhook} ->
          Moderation.log(admin_id, "webhook.updated", "webhook", webhook.id, %{
            url: webhook.url,
            events: webhook.events
          })

          conn |> put_status(:ok) |> json(%{data: serialize_webhook(webhook)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "webhook.not_found"})

        {:error, %Ecto.Changeset{} = changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_webhook(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "settings.manage") do
      admin_id = conn.assigns.current_identity.id

      case Moderation.delete_webhook(id) do
        {:ok, webhook} ->
          Moderation.log(admin_id, "webhook.deleted", "webhook", id, %{
            url: webhook.url
          })

          conn |> put_status(:ok) |> json(%{message: "webhook.deleted"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "webhook.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── IP Bans ─────────────────────────────────────────────────────────

  def list_ip_bans(conn, _params) do
    with :ok <- require_permission(conn, "users.suspend") do
      bans = Moderation.list_ip_bans()

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(bans, &serialize_ip_ban/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_ip_ban(conn, params) do
    with :ok <- require_permission(conn, "users.suspend") do
      admin_id = conn.assigns.current_identity.id

      attrs = %{
        "ip_address" => params["ip_address"],
        "subnet_mask" => params["subnet_mask"],
        "reason" => params["reason"],
        "expires_at" => params["expires_at"],
        "created_by" => admin_id
      }

      case Moderation.create_ip_ban(attrs) do
        {:ok, ban} ->
          Moderation.log(admin_id, "ip_ban.created", "ip_ban", ban.id, %{
            ip_address: ban.ip_address,
            subnet_mask: ban.subnet_mask,
            reason: ban.reason
          })

          conn |> put_status(:created) |> json(%{data: serialize_ip_ban(ban)})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_ip_ban(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.suspend") do
      admin_id = conn.assigns.current_identity.id

      case Moderation.delete_ip_ban(id) do
        {:ok, _} ->
          Moderation.log(admin_id, "ip_ban.deleted", "ip_ban", id, %{})
          conn |> put_status(:ok) |> json(%{message: "ip_ban.deleted"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "ip_ban.not_found"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "ip_ban.delete_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Email Domain Bans ──────────────────────────────────────────────

  def list_email_domain_bans(conn, _params) do
    with :ok <- require_permission(conn, "users.manage") do
      bans = Moderation.list_email_domain_bans()

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(bans, &serialize_email_domain_ban/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_email_domain_ban(conn, params) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      attrs = %{
        "domain" => params["domain"],
        "reason" => params["reason"],
        "created_by" => admin_id
      }

      case Moderation.create_email_domain_ban(attrs) do
        {:ok, ban} ->
          Moderation.log(admin_id, "email_domain_ban.created", "email_domain_ban", ban.id, %{
            domain: ban.domain,
            reason: ban.reason
          })

          conn |> put_status(:created) |> json(%{data: serialize_email_domain_ban(ban)})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_email_domain_ban(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      case Moderation.delete_email_domain_ban(id) do
        {:ok, _} ->
          Moderation.log(admin_id, "email_domain_ban.deleted", "email_domain_ban", id, %{})
          conn |> put_status(:ok) |> json(%{message: "email_domain_ban.deleted"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "email_domain_ban.not_found"})

        {:error, _} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "email_domain_ban.delete_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Appeals (Admin) ──────────────────────────────────────────────────

  def list_appeals(conn, params) do
    with :ok <- require_permission(conn, "users.manage") do
      opts = [
        status: params["status"],
        limit: clamp_limit(params["limit"]),
        offset: parse_int(params["offset"], 0)
      ]

      appeals = Moderation.list_appeals(opts)

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(appeals, &serialize_appeal/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def approve_appeal(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id
      response = params["response"]

      case Moderation.approve_appeal(id, admin_id, response) do
        {:ok, appeal} ->
          Moderation.log(admin_id, "appeal.approved", "appeal", appeal.id, %{
            action_type: appeal.action_type,
            response: response
          })

          notify_appeal_outcome(appeal, admin_id, response, :approved)

          conn |> put_status(:ok) |> json(%{data: serialize_appeal(appeal)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "appeal.not_found"})

        {:error, :already_reviewed} ->
          conn |> put_status(:conflict) |> json(%{error: "appeal.already_reviewed"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "appeal.approve_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def reject_appeal(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id
      response = params["response"]

      case Moderation.reject_appeal(id, admin_id, response) do
        {:ok, appeal} ->
          Moderation.log(admin_id, "appeal.rejected", "appeal", appeal.id, %{
            action_type: appeal.action_type,
            response: response
          })

          notify_appeal_outcome(appeal, admin_id, response, :rejected)

          conn |> put_status(:ok) |> json(%{data: serialize_appeal(appeal)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "appeal.not_found"})

        {:error, :already_reviewed} ->
          conn |> put_status(:conflict) |> json(%{error: "appeal.already_reviewed"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "appeal.reject_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Moderation Notes ────────────────────────────────────────────────

  def list_moderation_notes(conn, %{"id" => identity_id}) do
    with :ok <- require_permission(conn, "users.view") do
      notes = Moderation.list_moderation_notes(identity_id)

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(notes, &serialize_moderation_note/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_moderation_note(conn, %{"id" => identity_id} = params) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      attrs = %{
        "target_identity_id" => identity_id,
        "author_id" => admin_id,
        "content" => params["content"]
      }

      case Moderation.create_moderation_note(attrs) do
        {:ok, note} ->
          Moderation.log(admin_id, "moderation_note.created", "moderation_note", note.id, %{
            target_identity_id: identity_id
          })

          conn |> put_status(:created) |> json(%{data: serialize_moderation_note(note)})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_moderation_note(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      case Moderation.delete_moderation_note(id) do
        {:ok, _} ->
          Moderation.log(admin_id, "moderation_note.deleted", "moderation_note", id, %{})
          conn |> put_status(:ok) |> json(%{message: "moderation_note.deleted"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "moderation_note.not_found"})

        {:error, _} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "moderation_note.delete_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Admin Post Management ──────────────────────────────────────────

  def show_post(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      case Posts.admin_get_post(id) do
        {:ok, post} ->
          conn |> put_status(:ok) |> json(%{data: serialize_admin_post_detail(post)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "post.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # Richer payload for /admin/posts/:id — bundles everything the
  # admin detail page needs in one round-trip: post + author summary,
  # media attachments, reports filed against this post, audit log
  # entries referencing it, and a count of still-pending reports
  # against the same author (so the admin can spot repeat patterns
  # without clicking through).
  defp serialize_admin_post_detail(post) do
    import Ecto.Query

    post = Hybridsocial.Repo.preload(post, [:media_attachments, :identity])

    base = serialize_post(post)

    reports =
      Hybridsocial.Moderation.Report
      |> where([r], r.target_type == "post" and r.target_id == ^post.id)
      |> order_by([r], desc: r.inserted_at)
      |> Hybridsocial.Repo.all()
      |> Hybridsocial.Repo.preload(:reporter)

    audit_entries =
      Hybridsocial.Moderation.AuditLog
      |> where([a], a.target_type == "post" and a.target_id == ^post.id)
      |> order_by([a], desc: a.created_at)
      |> limit(50)
      |> Hybridsocial.Repo.all()
      |> Hybridsocial.Repo.preload(:actor)

    author_pending_reports =
      if post.identity_id do
        Hybridsocial.Moderation.Report
        |> where([r], r.reported_id == ^post.identity_id and r.status == "pending")
        |> Hybridsocial.Repo.aggregate(:count)
      else
        0
      end

    Map.merge(base, %{
      media:
        Enum.map(post.media_attachments || [], fn m ->
          %{
            id: m.id,
            content_type: m.content_type,
            alt_text: m.alt_text,
            storage_path: m.storage_path,
            remote_url: m.remote_url
          }
        end),
      reports: Enum.map(reports, &serialize_post_report/1),
      audit_log: Enum.map(audit_entries, &serialize_post_audit_entry/1),
      author_pending_reports: author_pending_reports
    })
  end

  defp serialize_post_report(report) do
    %{
      id: report.id,
      category: report.category,
      # Report has no `comment` field; reading one raised KeyError and 500'd
      # /admin/posts/:id for every post that had been reported.
      comment: report.description,
      status: report.status,
      created_at: report.inserted_at,
      reporter: serialize_audit_actor(report.reporter)
    }
  end

  defp serialize_post_audit_entry(entry) do
    %{
      id: entry.id,
      action: entry.action,
      details: entry.details,
      created_at: entry.created_at,
      actor: serialize_audit_actor(entry.actor)
    }
  end

  def delete_post(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id
      reason = params["reason"]

      case Posts.admin_delete_post(id, admin_id, reason) do
        {:ok, post} ->
          conn |> put_status(:ok) |> json(%{data: serialize_post(post)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "post.not_found"})

        {:error, :reason_required} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "moderation.reason_required"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "post.delete_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def force_sensitive(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Posts.admin_force_sensitive(id, admin_id, params["reason"]) do
        {:ok, post} ->
          conn |> put_status(:ok) |> json(%{data: serialize_post(post)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "post.not_found"})

        {:error, :reason_required} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "moderation.reason_required"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "post.update_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def hide_post(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Posts.admin_hide_post(id, admin_id) do
        {:ok, post} ->
          conn |> put_status(:ok) |> json(%{data: serialize_post(post)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "post.not_found"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "post.update_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def unhide_post(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Posts.admin_unhide_post(id, admin_id) do
        {:ok, post} ->
          conn |> put_status(:ok) |> json(%{data: serialize_post(post)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "post.not_found"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "post.update_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def lock_replies(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Posts.admin_lock_replies(id, admin_id) do
        {:ok, post} ->
          conn |> put_status(:ok) |> json(%{data: serialize_post(post)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "post.not_found"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "post.update_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def unlock_replies(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Posts.admin_unlock_replies(id, admin_id) do
        {:ok, post} ->
          conn |> put_status(:ok) |> json(%{data: serialize_post(post)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "post.not_found"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "post.update_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def refetch_post(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Posts.admin_refetch_post(id, admin_id) do
        {:ok, post} ->
          conn |> put_status(:ok) |> json(%{data: serialize_post(post)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "post.not_found"})

        {:error, :not_remote} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "post.not_remote"})

        {:error, :domain_suspended} ->
          conn |> put_status(:forbidden) |> json(%{error: "post.origin_suspended"})

        {:error, :gone} ->
          conn |> put_status(:gone) |> json(%{error: "post.origin_gone"})

        {:error, reason} ->
          conn
          |> put_status(:bad_gateway)
          |> json(%{error: "post.refetch_failed", details: inspect(reason)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def remove_sensitive(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Posts.admin_remove_sensitive(id, admin_id) do
        {:ok, post} ->
          conn |> put_status(:ok) |> json(%{data: serialize_post(post)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "post.not_found"})

        {:error, _} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: "post.update_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Moderation Queue ──────────────────────────────────────────────────

  def list_moderation_queue(conn, params) do
    with :ok <- require_permission(conn, "content.manage") do
      opts = [
        status: params["status"],
        item_type: params["item_type"],
        severity: params["severity"],
        limit: clamp_limit(params["limit"]),
        offset: parse_int(params["offset"], 0)
      ]

      items = Moderation.list_queue(opts)

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(items, &serialize_queued_item/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def moderation_queue_stats(conn, _params) do
    with :ok <- require_permission(conn, "content.manage") do
      stats = Moderation.queue_stats()

      conn
      |> put_status(:ok)
      |> json(%{data: stats})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def approve_queued_item(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Moderation.approve_queued_item(id, admin_id) do
        {:ok, item} ->
          Moderation.log(admin_id, "queue_item.approved", "queued_item", id, %{
            item_type: item.item_type,
            item_id: item.item_id
          })

          conn |> put_status(:ok) |> json(%{data: serialize_queued_item(item)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "queued_item.not_found"})

        {:error, :already_reviewed} ->
          conn |> put_status(:conflict) |> json(%{error: "queued_item.already_reviewed"})

        {:error, _} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "queued_item.approve_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def reject_queued_item(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id
      reason = params["reason"] || ""

      case Moderation.reject_queued_item(id, admin_id, reason) do
        {:ok, item} ->
          Moderation.log(admin_id, "queue_item.rejected", "queued_item", id, %{
            item_type: item.item_type,
            item_id: item.item_id,
            reason: reason
          })

          conn |> put_status(:ok) |> json(%{data: serialize_queued_item(item)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "queued_item.not_found"})

        {:error, :already_reviewed} ->
          conn |> put_status(:conflict) |> json(%{error: "queued_item.already_reviewed"})

        {:error, :reason_required} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "moderation.reason_required"})

        {:error, _} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "queued_item.reject_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def escalate_queued_item(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Moderation.escalate_queued_item(id, admin_id) do
        {:ok, item} ->
          conn |> put_status(:ok) |> json(%{data: serialize_queued_item(item)})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "queued_item.not_found"})

        {:error, :cannot_escalate} ->
          conn |> put_status(:conflict) |> json(%{error: "queued_item.cannot_escalate"})

        {:error, _} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "queued_item.escalate_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Defederation Cleanup ─────────────────────────────────────────────

  alias Hybridsocial.Federation.Cleanup

  def purge_instance_content(conn, %{"id" => domain}) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id

      case Federation.get_instance_policy(domain) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "instance_policy.not_found"})

        %{policy: "suspend"} ->
          {:ok, stats} = Cleanup.purge_instance_content(domain)

          Moderation.log(
            admin_id,
            "instance.content_purged",
            "instance_policy",
            domain,
            stats
          )

          conn |> put_status(:ok) |> json(%{data: stats})

        _policy ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "instance_policy.not_suspended"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def purge_instance_preview(conn, %{"id" => domain}) do
    with :ok <- require_permission(conn, "federation.manage") do
      case Federation.get_instance_policy(domain) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "instance_policy.not_found"})

        _policy ->
          {:ok, stats} = Cleanup.purge_instance_content(domain, dry_run: true)
          conn |> put_status(:ok) |> json(%{data: stats})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Media Hash Bans ─────────────────────────────────────────────────

  def list_media_hash_bans(conn, _params) do
    with :ok <- require_permission(conn, "content.manage") do
      bans = Moderation.list_media_hash_bans()

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(bans, &serialize_media_hash_ban/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_media_hash_ban(conn, params) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      attrs = %{
        "hash" => params["hash"],
        "hash_type" => params["hash_type"] || "sha256",
        "description" => params["description"],
        "created_by" => admin_id
      }

      case Moderation.create_media_hash_ban(attrs) do
        {:ok, ban} ->
          Moderation.log(admin_id, "media_hash_ban.created", "media_hash_ban", ban.id, %{
            hash: ban.hash,
            hash_type: ban.hash_type,
            description: ban.description
          })

          conn |> put_status(:created) |> json(%{data: serialize_media_hash_ban(ban)})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_media_hash_ban_from_post(conn, %{"post_id" => post_id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id
      do_ban_post_media(conn, post_id, admin_id)
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp do_ban_post_media(conn, post_id, admin_id) do
    case Hybridsocial.Social.Posts.get_post(post_id) do
      nil ->
        conn |> put_status(:not_found) |> json(%{error: "post.not_found"})

      post ->
        media_files = get_post_media(post)

        if media_files == [] do
          conn |> put_status(:unprocessable_entity) |> json(%{error: "post.no_media"})
        else
          bans = ban_media_files(media_files, admin_id)

          Moderation.log(admin_id, "media_hash_ban.from_post", "post", post_id, %{
            bans_created: length(bans)
          })

          conn
          |> put_status(:created)
          |> json(%{data: Enum.map(bans, &serialize_media_hash_ban/1)})
        end
    end
  end

  defp ban_media_files(media_files, admin_id) do
    Enum.reduce(media_files, [], fn media_file, acc ->
      case compute_and_ban_media(media_file, admin_id) do
        {:ok, ban} -> [ban | acc]
        _ -> acc
      end
    end)
  end

  defp get_post_media(post) do
    import Ecto.Query
    alias Hybridsocial.Media.MediaFile

    post_time = post.inserted_at
    window_start = DateTime.add(post_time, -60, :second)
    window_end = DateTime.add(post_time, 60, :second)

    MediaFile
    |> where([m], m.identity_id == ^post.identity_id)
    |> where([m], m.inserted_at >= ^window_start and m.inserted_at <= ^window_end)
    |> where([m], is_nil(m.deleted_at))
    |> Hybridsocial.Repo.all()
  end

  defp compute_and_ban_media(media_file, admin_id) do
    alias Hybridsocial.Media.Storage

    storage_path = media_file.storage_path

    case Hybridsocial.Media.Hash.compute_hash(Storage.uploads_dir() <> "/" <> storage_path) do
      {:ok, hash} ->
        attrs = %{
          "hash" => hash,
          "hash_type" => "sha256",
          "description" => "Banned from post media",
          "created_by" => admin_id
        }

        Moderation.create_media_hash_ban(attrs)

      _ ->
        {:error, :hash_failed}
    end
  end

  def delete_media_hash_ban(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      case Moderation.delete_media_hash_ban(id) do
        {:ok, _} ->
          Moderation.log(admin_id, "media_hash_ban.deleted", "media_hash_ban", id, %{})
          conn |> put_status(:ok) |> json(%{message: "media_hash_ban.deleted"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "media_hash_ban.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Hashtag Blocks ───────────────────────────────────────────────────

  def list_hashtag_blocks(conn, _params) do
    with :ok <- require_permission(conn, "content.manage") do
      blocks = Moderation.list_blocked_hashtags()
      conn |> put_status(:ok) |> json(%{data: Enum.map(blocks, &serialize_hashtag_block/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_hashtag_block(conn, params) do
    with :ok <- require_permission(conn, "content.manage") do
      admin_id = conn.assigns.current_identity.id

      attrs = %{
        "name" => params["name"],
        "action" => params["action"] || "no_trending",
        "reason" => params["reason"],
        "created_by" => admin_id
      }

      case Moderation.block_hashtag(attrs) do
        {:ok, block} ->
          Moderation.log(admin_id, "hashtag_block.created", "hashtag_block", block.id, %{
            name: block.name,
            action: block.action,
            reason: block.reason
          })

          conn |> put_status(:created) |> json(%{data: serialize_hashtag_block(block)})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_hashtag_block(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "content.manage"),
         {:ok, block_id} <- Ecto.UUID.cast(id),
         {:ok, block} <- Moderation.unblock_hashtag(block_id) do
      admin_id = conn.assigns.current_identity.id

      Moderation.log(admin_id, "hashtag_block.deleted", "hashtag_block", block.id, %{
        name: block.name
      })

      conn |> put_status(:ok) |> json(%{message: "hashtag_block.deleted"})
    else
      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "hashtag_block.not_found"})

      :error ->
        conn |> put_status(:not_found) |> json(%{error: "hashtag_block.not_found"})

      {:error, perm} ->
        deny(conn, perm)
    end
  end

  # ── Serializers ──────────────────────────────────────────────────────

  defp serialize_hashtag_block(block) do
    %{
      id: block.id,
      name: block.name,
      action: block.action,
      reason: block.reason,
      created_by: block.created_by,
      created_at: block.inserted_at
    }
  end

  defp serialize_media_hash_ban(ban) do
    %{
      id: ban.id,
      hash: ban.hash,
      hash_type: ban.hash_type,
      description: ban.description,
      created_by: ban.created_by,
      created_at: ban.inserted_at
    }
  end

  defp serialize_post(post) do
    %{
      id: post.id,
      content: post.content,
      content_html: post.content_html,
      post_type: post.post_type,
      visibility: post.visibility,
      sensitive: post.sensitive,
      spoiler_text: post.spoiler_text,
      language: post.language,
      identity_id: post.identity_id,
      parent_id: post.parent_id,
      root_id: post.root_id,
      quote_id: post.quote_id,
      ap_id: post.ap_id,
      reply_count: post.reply_count,
      boost_count: post.boost_count,
      reaction_count: post.reaction_count,
      is_pinned: post.is_pinned,
      published_at: post.published_at,
      edited_at: post.edited_at,
      deleted_at: post.deleted_at,
      hidden_at: post.hidden_at,
      replies_locked_at: post.replies_locked_at,
      created_at: post.inserted_at,
      identity:
        if(Ecto.assoc_loaded?(post.identity) && post.identity,
          do: %{
            id: post.identity.id,
            handle: post.identity.handle,
            display_name: post.identity.display_name
          }
        )
    }
  end

  defp serialize_queued_item(item) do
    %{
      id: item.id,
      item_type: item.item_type,
      item_id: item.item_id,
      source: item.source,
      reason: item.reason,
      severity: item.severity,
      status: item.status,
      reviewed_by: item.reviewed_by,
      reviewed_at: item.reviewed_at,
      created_at: item.inserted_at,
      updated_at: item.updated_at
    }
  end

  defp serialize_appeal(appeal) do
    %{
      id: appeal.id,
      identity_id: appeal.identity_id,
      action_type: appeal.action_type,
      reason: appeal.reason,
      status: appeal.status,
      reviewed_by: appeal.reviewed_by,
      reviewed_at: appeal.reviewed_at,
      response: appeal.response,
      created_at: appeal.inserted_at,
      takedown:
        if(appeal.takedown, do: Map.take(appeal.takedown, [:target_type, :target_id, :reason])),
      account:
        if(appeal.identity,
          do: %{
            id: appeal.identity.id,
            handle: appeal.identity.handle,
            display_name: appeal.identity.display_name
          }
        )
    }
  end

  defp serialize_moderation_note(note) do
    %{
      id: note.id,
      target_identity_id: note.target_identity_id,
      author_id: note.author_id,
      content: note.content,
      created_at: note.inserted_at,
      author:
        if(note.author,
          do: %{
            id: note.author.id,
            handle: note.author.handle,
            display_name: note.author.display_name
          }
        )
    }
  end

  defp serialize_ip_ban(ban) do
    %{
      id: ban.id,
      ip_address: ban.ip_address,
      subnet_mask: ban.subnet_mask,
      reason: ban.reason,
      expires_at: ban.expires_at,
      created_by: ban.created_by,
      created_at: ban.inserted_at
    }
  end

  defp serialize_email_domain_ban(ban) do
    %{
      id: ban.id,
      domain: ban.domain,
      reason: ban.reason,
      created_by: ban.created_by,
      created_at: ban.inserted_at
    }
  end

  defp serialize_report(report) do
    # The admin page renders report.reporter / report.target_account /
    # report.target_post — so embed each, not just bare IDs. Reporter
    # and reported are already preloaded by Moderation.list_reports/1;
    # we only have to resolve the target post here.
    reporter =
      case report.reporter do
        %Hybridsocial.Accounts.Identity{} = i -> serialize_account(i)
        _ -> nil
      end

    target_account =
      case report.reported do
        %Hybridsocial.Accounts.Identity{} = i -> serialize_account(i)
        _ -> nil
      end

    target_post =
      if report.target_type == "post" and is_binary(report.target_id) do
        case Hybridsocial.Repo.get(Hybridsocial.Social.Post, report.target_id) do
          nil ->
            nil

          post ->
            %{
              id: post.id,
              content: post.content,
              content_html: post.content_html,
              created_at: post.inserted_at,
              visibility: post.visibility,
              deleted_at: post.deleted_at
            }
        end
      end

    %{
      id: report.id,
      reporter_id: report.reporter_id,
      reported_id: report.reported_id,
      reporter: reporter,
      target_account: target_account,
      target_post: target_post,
      target_type: report.target_type,
      target_id: report.target_id,
      category: report.category,
      description: report.description,
      comment: report.description,
      status: report.status,
      assigned_to: report.assigned_to,
      assigned_moderator: serialize_loaded_actor(report.assigned_moderator),
      action_taken: report.action_taken,
      federated: report.federated,
      tier: report.tier,
      group_id: report.group_id,
      escalated_at: report.escalated_at,
      resolved_at: report.resolved_at,
      created_at: report.inserted_at,
      updated_at: report.updated_at
    }
  end

  defp serialize_loaded_actor(%Hybridsocial.Accounts.Identity{} = i), do: serialize_audit_actor(i)
  defp serialize_loaded_actor(_), do: nil

  # GET /admin/reports/:id — the list payload plus what a moderator needs
  # to decide without leaving the page: the full reported post (author,
  # CW, media), who escalated it and from which group, this report's own
  # action trail, and the reported account's other reports.
  defp serialize_report_detail(report) do
    related = Moderation.related_reports(report)

    escalated_by =
      if report.escalated_by,
        do:
          report.escalated_by |> Hybridsocial.Accounts.get_identity() |> serialize_loaded_actor()

    group =
      if report.group_id do
        case Hybridsocial.Repo.get(Hybridsocial.Groups.Group, report.group_id) do
          nil -> nil
          g -> %{id: g.id, name: g.name}
        end
      end

    report
    |> serialize_report()
    |> Map.merge(%{
      target_post: report_detail_post(report),
      escalated_by: escalated_by,
      group: group,
      audit_log: Enum.map(Moderation.report_audit_log(report.id), &serialize_post_audit_entry/1),
      related_reports:
        Enum.map(related, fn r ->
          %{
            id: r.id,
            category: r.category,
            status: r.status,
            target_type: r.target_type,
            created_at: r.inserted_at,
            reporter: serialize_loaded_actor(r.reporter)
          }
        end),
      reported_open_reports: Moderation.open_report_count_for(report.reported_id)
    })
  end

  defp report_detail_post(%{target_type: "post", target_id: id}) when is_binary(id) do
    case Hybridsocial.Repo.get(Hybridsocial.Social.Post, id) do
      nil ->
        nil

      post ->
        post = Hybridsocial.Repo.preload(post, [:media_attachments, :identity])

        %{
          id: post.id,
          content: post.content,
          content_html: post.content_html,
          spoiler_text: post.spoiler_text,
          sensitive: post.sensitive,
          visibility: post.visibility,
          created_at: post.inserted_at,
          edited_at: post.edited_at,
          deleted_at: post.deleted_at,
          author: serialize_loaded_actor(post.identity),
          media:
            Enum.map(post.media_attachments || [], fn m ->
              %{
                id: m.id,
                content_type: m.content_type,
                alt_text: m.alt_text,
                storage_path: m.storage_path,
                remote_url: m.remote_url
              }
            end)
        }
    end
  end

  defp report_detail_post(_), do: nil

  defp serialize_audit_entry(entry) do
    # Wrap target resolution so a broken resolver clause can never
    # 500 the whole audit log — the page is near-useless if it fails
    # entirely, so degrade to the raw id/type instead.
    target =
      try do
        resolve_audit_target(entry.target_type, entry.target_id)
      rescue
        _ -> nil
      end

    %{
      id: entry.id,
      actor: serialize_audit_actor(entry.actor),
      action: entry.action,
      target_type: entry.target_type,
      target_id: entry.target_id,
      target: target,
      details: entry.details,
      ip_address: entry.ip_address,
      created_at: entry.created_at
    }
  end

  # Actor is nil for pre-auth events (auth.login_failed, auth.register)
  # and for actions fired by the system. Emit an explicit shape in both
  # cases so the frontend can render "system" without guessing.
  defp serialize_audit_actor(nil), do: nil

  defp serialize_audit_actor(%Hybridsocial.Accounts.Identity{} = actor) do
    %{
      id: actor.id,
      handle: actor.handle,
      display_name: actor.display_name,
      avatar_url: HybridsocialWeb.Helpers.Account.remote_image(actor.avatar_url)
    }
  end

  # Turns `(target_type, target_id)` into a small struct the UI can
  # show verbatim — e.g. `report #5995f424` becomes
  # `{label: "report from @alice against @bob", category: "spam"}`.
  # Each clause deliberately does at most one indexed lookup so the
  # audit-log list doesn't N+1 on large pages.
  defp resolve_audit_target(_type, nil), do: nil

  defp resolve_audit_target("identity", id) do
    case Accounts.get_identity(id) do
      nil -> %{label: "identity (deleted)", deleted: true}
      %{handle: h, display_name: d} -> %{label: "@#{h}", handle: h, display_name: d}
    end
  end

  defp resolve_audit_target("post", id) do
    case Hybridsocial.Repo.get(Hybridsocial.Social.Post, id) do
      nil ->
        %{label: "post (deleted)", deleted: true}

      %{content: content, identity_id: author_id} ->
        excerpt =
          (content || "") |> String.slice(0, 80) |> String.replace(~r/\s+/, " ")

        author = author_id && Accounts.get_identity(author_id)
        handle = author && author.handle
        %{label: "post by @#{handle || "?"}", excerpt: excerpt, author_handle: handle}
    end
  end

  defp resolve_audit_target("report", id) do
    case Moderation.get_report(id) do
      nil ->
        %{label: "report (deleted)", deleted: true}

      report ->
        reporter_handle = report.reporter && report.reporter.handle
        reported_handle = report.reported && report.reported.handle

        %{
          label: "report: @#{reporter_handle || "?"} → @#{reported_handle || "?"}",
          reporter_handle: reporter_handle,
          reported_handle: reported_handle,
          category: report.category,
          status: report.status
        }
    end
  end

  defp resolve_audit_target("setting", key) do
    %{label: "setting: #{key}", key: key}
  end

  defp resolve_audit_target("instance_policy", domain) do
    %{label: "instance: #{domain}", domain: domain}
  end

  defp resolve_audit_target("relay", id) do
    case Hybridsocial.Repo.get(Hybridsocial.Federation.Relay, id) do
      nil -> %{label: "relay (deleted)", deleted: true}
      relay -> %{label: "relay: #{relay.inbox_url}", inbox_url: relay.inbox_url}
    end
  end

  defp resolve_audit_target("webhook", id) do
    case Hybridsocial.Repo.get(Hybridsocial.Moderation.Webhook, id) do
      nil -> %{label: "webhook (deleted)", deleted: true}
      hook -> %{label: "webhook: #{hook.url}", url: hook.url}
    end
  end

  defp resolve_audit_target("invite", id) do
    case Hybridsocial.Repo.get(Hybridsocial.Accounts.Invite, id) do
      nil -> %{label: "invite (deleted)", deleted: true}
      invite -> %{label: "invite: #{invite.code}", code: invite.code}
    end
  end

  defp resolve_audit_target("content_filter", id) do
    case Hybridsocial.Repo.get(Hybridsocial.Moderation.ContentFilter, id) do
      nil -> %{label: "filter (deleted)", deleted: true}
      f -> %{label: "filter: #{f.pattern}", pattern: f.pattern, action: f.action}
    end
  end

  defp resolve_audit_target("ip_ban", id) do
    case Hybridsocial.Repo.get(Hybridsocial.Moderation.IpBan, id) do
      nil -> %{label: "ip_ban (deleted)", deleted: true}
      b -> %{label: "ip: #{b.ip_address}", ip_address: b.ip_address, reason: b.reason}
    end
  end

  defp resolve_audit_target("email_domain_ban", id) do
    case Hybridsocial.Repo.get(Hybridsocial.Moderation.EmailDomainBan, id) do
      nil -> %{label: "email domain (deleted)", deleted: true}
      b -> %{label: "email domain: #{b.domain}", domain: b.domain, reason: b.reason}
    end
  end

  defp resolve_audit_target("media_hash_ban", id) do
    case Hybridsocial.Repo.get(Hybridsocial.Moderation.MediaHashBan, id) do
      nil -> %{label: "media hash (deleted)", deleted: true}
      b -> %{label: "hash: #{String.slice(b.hash || "", 0, 12)}…", hash: b.hash, reason: b.reason}
    end
  end

  defp resolve_audit_target("moderation_note", _id) do
    # The note itself is a free-text admin comment attached to an
    # identity; no useful standalone label. Surface action + details.
    %{label: "moderation note"}
  end

  defp resolve_audit_target("queued_item", _id) do
    %{label: "queue item"}
  end

  defp resolve_audit_target("appeal", id) do
    case Moderation.get_appeal(id) do
      nil ->
        %{label: "appeal (deleted)", deleted: true}

      appeal ->
        identity_handle = appeal.identity && appeal.identity.handle

        %{
          label: "appeal by @#{identity_handle || "?"}",
          identity_handle: identity_handle,
          action_type: appeal.action_type,
          status: appeal.status
        }
    end
  end

  defp resolve_audit_target("announcement", id) do
    case Hybridsocial.Repo.get(Hybridsocial.Admin.Announcement, id) do
      nil ->
        %{label: "announcement (deleted)", deleted: true}

      a ->
        excerpt = (a.content || "") |> String.slice(0, 60) |> String.replace(~r/\s+/, " ")
        %{label: "announcement: #{excerpt}", excerpt: excerpt}
    end
  end

  defp resolve_audit_target("backup", id) do
    %{label: "backup: #{id}"}
  end

  # Unknown target type — fall back to the raw id so we at least show
  # something, not "#5995f424". Logs an info so we can add a clause.
  defp resolve_audit_target(type, id) when is_binary(type) do
    %{label: "#{type}: #{id}"}
  end

  defp serialize_account(identity) do
    local_host = URI.parse(HybridsocialWeb.Endpoint.url()).host
    {domain, remote_handle} = extract_remote_info(identity, local_host)
    is_local = is_nil(domain)

    # For remote users, extract the real handle from the AP URL
    display_handle = if is_local, do: identity.handle, else: remote_handle || identity.handle

    acct =
      if is_local do
        identity.handle
      else
        "#{display_handle}@#{domain}"
      end

    # The User row only exists for local accounts — remote identities
    # federate in with no password/email, so email and two_factor_enabled
    # surface as nil there.
    user =
      case identity.user do
        %Hybridsocial.Accounts.User{} = u -> u
        _ -> nil
      end

    %{
      id: identity.id,
      handle: display_handle,
      acct: acct,
      display_name: identity.display_name,
      bio: identity.bio,
      avatar_url: HybridsocialWeb.Helpers.Account.remote_image(identity.avatar_url),
      header_url: HybridsocialWeb.Helpers.Account.remote_image(identity.header_url),
      type: HybridsocialWeb.Helpers.Account.api_type(identity.type),
      domain: domain,
      is_local: is_local,
      is_suspended: identity.is_suspended,
      is_silenced: identity.is_silenced,
      silenced_until: identity.silenced_until,
      silence_reason: identity.silence_reason,
      is_shadow_banned: identity.is_shadow_banned,
      force_sensitive: identity.force_sensitive,
      post_limits: identity.post_limits || %{},
      search_indexing_blocked: Map.get(identity, :search_indexing_blocked, false),
      is_admin: identity.is_admin,
      is_bot: identity.is_bot,
      force_bot: Map.get(identity, :force_bot, false),
      trust_level: identity.trust_level,
      trust_level_locked: identity.trust_level_locked,
      email: user && user.email,
      email_confirmed: user != nil and not is_nil(user.confirmed_at),
      confirmed_at: user && user.confirmed_at,
      verification_tier: identity.verification_tier || "free",
      verified_at: identity.verified_at,
      is_verified: Hybridsocial.Accounts.Identity.verified?(identity),
      two_factor_enabled: (user && user.otp_enabled) || false,
      parent_identity_id: Map.get(identity, :parent_identity_id),
      created_at: identity.inserted_at
    }
  end

  defp extract_remote_info(identity, local_host) do
    case identity.ap_actor_url do
      url when is_binary(url) and url != "" ->
        uri = URI.parse(url)
        host = uri.host

        if is_binary(host) and host != local_host do
          # Extract handle from AP URL path (e.g., /users/ahmad -> ahmad)
          remote_handle =
            case uri.path do
              "/users/" <> handle -> handle
              "/u/" <> handle -> handle
              "/@" <> handle -> handle
              path when is_binary(path) -> path |> String.split("/") |> List.last()
              _ -> nil
            end

          {host, remote_handle}
        else
          {nil, nil}
        end

      _ ->
        {nil, nil}
    end
  end

  defp serialize_filter(filter) do
    %{
      id: filter.id,
      type: filter.type,
      pattern: filter.pattern,
      action: filter.action,
      replacement: filter.replacement,
      context: filter.context,
      scope: filter.scope,
      created_at: filter.inserted_at
    }
  end

  defp serialize_banned_domain(domain) do
    %{
      domain: domain.domain,
      type: domain.type,
      reason: domain.reason,
      created_at: domain.inserted_at
    }
  end

  defp serialize_relay(relay) do
    %{
      id: relay.id,
      inbox_url: relay.inbox_url,
      actor_url: relay.actor_url,
      style: if(relay.actor_url, do: "pleroma", else: "mastodon"),
      status: relay.status,
      last_error: relay.last_error,
      created_at: relay.inserted_at
    }
  end

  defp serialize_instance_policy(policy) do
    %{
      domain: policy.domain,
      policy: policy.policy,
      reason: policy.reason,
      created_by: policy.created_by,
      created_at: policy.inserted_at,
      updated_at: policy.updated_at
    }
  end

  defp serialize_webhook(webhook) do
    %{
      id: webhook.id,
      url: webhook.url,
      events: webhook.events,
      enabled: webhook.enabled,
      created_by: webhook.created_by,
      created_at: webhook.inserted_at,
      updated_at: webhook.updated_at
    }
  end

  defp serialize_webhook_delivery(d) do
    %{
      id: d.id,
      event: d.event,
      status: d.status,
      attempts: d.attempts,
      last_status_code: d.last_status_code,
      last_error: d.last_error,
      next_attempt_at: d.next_attempt_at,
      delivered_at: d.delivered_at,
      created_at: d.inserted_at
    }
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  defp parse_int(nil, default), do: default

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {int, _} -> int
      :error -> default
    end
  end

  defp parse_int(val, _default) when is_integer(val), do: val

  # ── Invite Codes ──────────────────────────────────────────────────

  def list_invites(conn, _params) do
    with :ok <- require_permission(conn, "users.manage") do
      invites = Accounts.list_invites()

      conn
      |> put_status(:ok)
      |> json(%{data: Enum.map(invites, &serialize_invite/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_invite(conn, params) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      attrs = %{
        "created_by" => admin_id,
        "max_uses" => params["max_uses"],
        "expires_at" => parse_datetime(params["expires_at"])
      }

      case Accounts.create_invite(attrs) do
        {:ok, invite} ->
          Moderation.log(admin_id, "invite.created", "invite", invite.id, %{
            code: invite.code,
            max_uses: invite.max_uses
          })

          invite = Hybridsocial.Repo.preload(invite, :creator)
          conn |> put_status(:created) |> json(%{data: serialize_invite(invite)})

        {:error, %Ecto.Changeset{} = changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "validation.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_invite(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      # The handler used to call Accounts.disable_invite/1 (soft-flag
      # `disabled: true`), but list_invites/0 didn't filter disabled
      # rows so the deleted code reappeared after a page refresh.
      # Hard-delete is what the UI promises and what the audit log
      # needs to reflect.
      case Accounts.delete_invite(id) do
        {:ok, invite} ->
          Moderation.log(admin_id, "invite.deleted", "invite", invite.id, %{code: invite.code})
          conn |> put_status(:ok) |> json(%{message: "invite.deleted"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "invite.not_found"})

        {:error, _} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "invite.delete_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp parse_datetime(nil), do: nil

  defp parse_datetime(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_), do: nil

  defp serialize_invite(invite) do
    %{
      id: invite.id,
      code: invite.code,
      max_uses: invite.max_uses,
      uses: invite.uses,
      expires_at: invite.expires_at,
      disabled: invite.disabled,
      created_by: if(invite.creator, do: invite.creator.handle, else: nil),
      created_at: invite.inserted_at
    }
  end

  # ── Trust Level ──────────────────────────────────────────────────

  # Body: `{"level": 0..4}` pins that level, so the automatic recompute
  # leaves it alone. `{"level": "auto"}` unpins it and recomputes now.
  def set_trust_level(conn, %{"id" => id} = params) do
    level = params["trust_level"] || params["level"]

    with :ok <- require_permission(conn, "users.manage"),
         {:ok, attrs} <- trust_level_attrs(level) do
      admin_id = conn.assigns.current_identity.id

      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity ->
          with {:ok, updated} <- Accounts.admin_update_identity(identity, attrs),
               {:ok, updated} <- Hybridsocial.Accounts.Trust.refresh_trust_level(updated) do
            Moderation.log(admin_id, "account.trust_level_set", "identity", id, %{
              trust_level: updated.trust_level,
              locked: updated.trust_level_locked
            })

            conn |> put_status(:ok) |> json(%{data: serialize_account(updated)})
          else
            {:error, _} ->
              conn
              |> put_status(:unprocessable_entity)
              |> json(%{error: "account.trust_level_update_failed"})
          end
      end
    else
      {:error, :invalid_trust_level} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{
          error: "account.trust_level_invalid",
          max: Hybridsocial.Accounts.Trust.max_level()
        })

      {:error, perm} ->
        deny(conn, perm)
    end
  end

  defp trust_level_attrs("auto"), do: {:ok, %{"trust_level_locked" => false}}

  defp trust_level_attrs(level) when is_binary(level) do
    case Integer.parse(level) do
      {int, ""} -> trust_level_attrs(int)
      _ -> {:error, :invalid_trust_level}
    end
  end

  defp trust_level_attrs(level) when is_integer(level) do
    if level in 0..Hybridsocial.Accounts.Trust.max_level() do
      {:ok, %{"trust_level" => level, "trust_level_locked" => true}}
    else
      {:error, :invalid_trust_level}
    end
  end

  defp trust_level_attrs(_), do: {:error, :invalid_trust_level}

  # --- User action wrappers (map /users/:id/<action> to account_action) ---

  def show_account(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.view") do
      case Accounts.get_identity(id) do
        nil -> conn |> put_status(:not_found) |> json(%{error: "account.not_found"})
        identity -> conn |> put_status(:ok) |> json(account_detail(identity))
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # Single-account detail view. Adds the fields the shared `serialize_account`
  # leaves out (it's mapped over the whole list, so per-row count queries would
  # be an N+1): post/follower counts and the last-active timestamp from the
  # user's most recent session. Also preloads `:user` so email / 2FA / verified
  # are populated for local accounts.
  defp account_detail(identity) do
    import Ecto.Query
    alias Hybridsocial.Repo
    alias Hybridsocial.Social.{Follow, Post}
    alias Hybridsocial.Auth.OAuthToken

    identity = Repo.preload(identity, :user)

    # Split so the panel can show posts / replies / media separately. All three
    # run through `admin_visible_posts/1`, which drops privately-addressed
    # statuses — see that function for why.
    base = admin_visible_posts(identity.id)

    post_count = base |> where([p], is_nil(p.parent_id)) |> Repo.aggregate(:count)
    reply_count = base |> where([p], not is_nil(p.parent_id)) |> Repo.aggregate(:count)

    media_count =
      base
      |> where(
        [p],
        fragment(
          "EXISTS (SELECT 1 FROM media m WHERE m.post_id = ? AND m.deleted_at IS NULL)",
          p.id
        )
      )
      |> Repo.aggregate(:count)

    followers_count =
      Follow
      |> where([f], f.followee_id == ^identity.id and f.status == :accepted)
      |> Repo.aggregate(:count)

    last_active_at =
      OAuthToken
      |> where([t], t.identity_id == ^identity.id)
      |> select([t], max(t.last_active_at))
      |> Repo.one()

    serialize_account(identity)
    |> Map.merge(%{
      security_keys_enabled: Hybridsocial.Auth.Webauthn.has_credentials?(identity.id),
      post_count: post_count,
      reply_count: reply_count,
      media_count: media_count,
      followers_count: followers_count,
      last_active_at: last_active_at
    })
  end

  @doc """
  GET /api/v1/admin/users/:id/statuses?type=posts|replies|media

  The account's own content, for the admin panel's Content tabs. Cursor
  paginated on `max_id`, newest first.
  """
  def account_statuses(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.view") do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity ->
          conn
          |> put_status(:ok)
          |> json(fetch_account_statuses(conn, identity, params))
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp fetch_account_statuses(conn, identity, params) do
    import Ecto.Query
    alias Hybridsocial.Repo

    viewer_id = conn.assigns[:current_identity] && conn.assigns.current_identity.id

    type_filter =
      case params["type"] do
        "replies" ->
          dynamic([p], not is_nil(p.parent_id))

        "media" ->
          dynamic(
            [p],
            fragment(
              "EXISTS (SELECT 1 FROM media m WHERE m.post_id = ? AND m.deleted_at IS NULL)",
              p.id
            )
          )

        # "posts" (and anything unrecognised) -> top-level only, so the Posts
        # tab doesn't repeat everything already under Replies.
        _ ->
          dynamic([p], is_nil(p.parent_id))
      end

    identity.id
    |> admin_visible_posts()
    |> where(^type_filter)
    |> admin_statuses_cursor(params["max_id"])
    |> order_by([p], desc: p.inserted_at, desc: p.id)
    |> limit(^clamp_limit(params["limit"]))
    |> preload([:identity, :quote])
    |> Repo.all()
    |> HybridsocialWeb.Serializers.PostSerializer.serialize_many(current_identity_id: viewer_id)
  end

  # An account's posts as the admin panel is allowed to see them.
  #
  # `direct` and `list` statuses are addressed to named recipients - private
  # messages that happen to be stored as posts (Mastodon-style DMs), not
  # published content. Browsing them here would be reading users' private mail
  # through the back door, which is a separate policy decision from "show me
  # what this account posted". They stay out unconditionally; a moderator who
  # needs a specific one still reaches it through a report.
  defp admin_visible_posts(identity_id) do
    import Ecto.Query

    Hybridsocial.Social.Post
    |> where([p], p.identity_id == ^identity_id and is_nil(p.deleted_at))
    |> where([p], p.visibility not in ["direct", "list"])
  end

  # Keyset on (inserted_at, id) to match the ORDER BY - a bare `p.id < max_id`
  # returns an arbitrary slice whenever the sort isn't by id.
  defp admin_statuses_cursor(query, max_id) when is_binary(max_id) and max_id != "" do
    import Ecto.Query
    alias Hybridsocial.Repo

    case Repo.one(
           from p in Hybridsocial.Social.Post,
             where: p.id == ^max_id,
             select: {p.inserted_at, p.id}
         ) do
      nil ->
        query

      {ts, pid} ->
        where(
          query,
          [p],
          fragment("(?, ?) < (?, ?)", p.inserted_at, p.id, ^ts, type(^pid, Ecto.UUID))
        )
    end
  end

  defp admin_statuses_cursor(query, _), do: query

  def suspend_account(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "suspend"))

  def unsuspend_account(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "unsuspend"))

  def warn_account(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "warn"))

  def silence_account(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "silence"))

  def unsilence_account(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "unsilence"))

  def shadow_ban_account(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "shadow_ban"))

  def unshadow_ban_account(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "unshadow_ban"))

  def force_sensitive_account(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "force_sensitive"))

  def unforce_sensitive_account(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "unforce_sensitive"))

  def revoke_sessions(conn, %{"id" => _id} = p),
    do: account_action(conn, Map.put(p, "action", "revoke_all_sessions"))

  def list_notes(conn, params), do: list_moderation_notes(conn, params)
  def create_note(conn, params), do: create_moderation_note(conn, params)

  # --- Account Approval Queue ---

  def pending_accounts(conn, _params) do
    with :ok <- require_permission(conn, "users.view") do
      pending = Accounts.pending_accounts()
      conn |> json(%{data: Enum.map(pending, fn %{identity: i} -> serialize_account(i) end)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def approve_account(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.edit") do
      case Accounts.approve_account(id) do
        {:ok, _} ->
          admin_id = conn.assigns.current_identity.id
          Moderation.log(admin_id, "account.approved", "identity", id, %{})
          send_approval_email(id)
          json(conn, %{status: "ok"})

        {:error, _} ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def reject_account(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.suspend"),
         :ok <- require_power_over(conn, id) do
      reason = params["reason"] || ""

      # Fire the rejection email BEFORE soft-deleting, because
      # reject_account/1 drops the identity and we need the email
      # address.
      send_rejection_email(id, reason)

      case Accounts.reject_account(id) do
        {:ok, _} ->
          admin_id = conn.assigns.current_identity.id
          Moderation.log(admin_id, "account.rejected", "identity", id, %{reason: reason})
          json(conn, %{status: "ok"})

        {:error, _} ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # Async, fire-and-forget — approval should succeed even if SMTP is
  # down. A logged warning is enough; admins can retry manually via
  # user detail page (Send password reset email pattern) if needed.
  defp send_approval_email(identity_id) do
    Task.Supervisor.start_child(Hybridsocial.TaskSupervisor, fn ->
      with identity when not is_nil(identity) <- Accounts.get_identity(identity_id),
           user when not is_nil(user) <- Accounts.get_user_by_identity(identity_id),
           true <- is_binary(user.email) and user.email != "" do
        email =
          identity
          |> Map.from_struct()
          |> Map.put(:email, user.email)
          |> Hybridsocial.Emails.account_approved_email()

        Hybridsocial.Mailer.deliver(email)
      end
    end)
  end

  # Tells the applicant how staff decided (#346): an in-app notification, and
  # an email sent directly, since the generic email channel is off by default.
  defp notify_verification_outcome(verification, admin_id, outcome) do
    Hybridsocial.Notifications.create_notification(%{
      recipient_id: verification.identity_id,
      actor_id: admin_id,
      type: "verification_#{outcome}"
    })

    Task.Supervisor.start_child(Hybridsocial.TaskSupervisor, fn ->
      with identity when not is_nil(identity) <- Accounts.get_identity(verification.identity_id),
           user when not is_nil(user) <- Accounts.get_user_by_identity(verification.identity_id),
           true <- is_binary(user.email) and user.email != "" do
        recipient = identity |> Map.from_struct() |> Map.put(:email, user.email)

        email =
          case outcome do
            :approved ->
              Hybridsocial.Emails.verification_approved_email(recipient)

            :rejected ->
              Hybridsocial.Emails.verification_rejected_email(
                recipient,
                verification.rejection_reason
              )
          end

        Hybridsocial.Mailer.deliver(email)
      end
    end)
  end

  # In-app and push, plus the email, which shares the pattern of account
  # approvals: async, fire-and-forget, skip if SMTP is unavailable. `outcome`
  # selects the texts (`:approved` or `:rejected`).
  defp notify_appeal_outcome(appeal, admin_id, response, outcome) do
    Hybridsocial.Notifications.create_notification(%{
      recipient_id: appeal.identity_id,
      actor_id: admin_id,
      type: "appeal_#{outcome}"
    })

    Task.Supervisor.start_child(Hybridsocial.TaskSupervisor, fn ->
      with identity when not is_nil(identity) <- Accounts.get_identity(appeal.identity_id),
           user when not is_nil(user) <- Accounts.get_user_by_identity(appeal.identity_id),
           true <- is_binary(user.email) and user.email != "" do
        recipient =
          identity
          |> Map.from_struct()
          |> Map.put(:email, user.email)

        email =
          case outcome do
            :approved -> Hybridsocial.Emails.appeal_approved_email(recipient, appeal, response)
            :rejected -> Hybridsocial.Emails.appeal_rejected_email(recipient, appeal, response)
          end

        Hybridsocial.Mailer.deliver(email)
      end
    end)
  end

  defp send_rejection_email(identity_id, reason) do
    Task.Supervisor.start_child(Hybridsocial.TaskSupervisor, fn ->
      with identity when not is_nil(identity) <- Accounts.get_identity(identity_id),
           user when not is_nil(user) <- Accounts.get_user_by_identity(identity_id),
           true <- is_binary(user.email) and user.email != "" do
        email =
          identity
          |> Map.from_struct()
          |> Map.put(:email, user.email)
          |> Hybridsocial.Emails.account_rejected_email(reason)

        Hybridsocial.Mailer.deliver(email)
      end
    end)
  end

  # --- Suggested Users Curation ---

  def suggest_user(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.edit") do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity ->
          {:ok, _} = Accounts.admin_update_identity(identity, %{"is_suggested" => true})
          json(conn, %{status: "ok"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def unsuggest_user(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.edit") do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity ->
          {:ok, _} = Accounts.admin_update_identity(identity, %{"is_suggested" => false})
          json(conn, %{status: "ok"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # --- Name Revocation ---

  def revoke_name(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.moderate") do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity ->
          {:ok, updated} =
            Accounts.admin_update_identity(identity, %{
              "is_name_revoked" => true,
              "display_name" => nil
            })

          admin_id = conn.assigns.current_identity.id
          Moderation.log(admin_id, "account.name_revoked", "identity", id, %{})
          json(conn, %{status: "ok", data: serialize_account(updated)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # --- Promotions Management ---

  def list_promotions(conn, params) do
    with :ok <- require_permission(conn, "settings.view") do
      opts = [
        status: params["status"],
        limit: parse_int(params["limit"], 50),
        offset: parse_int(params["offset"], 0)
      ]

      promos = Hybridsocial.Promotions.list_all_promotions(opts)
      json(conn, %{data: Enum.map(promos, &serialize_promotion/1)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # --- Force Bot ---

  def force_bot(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.moderate") do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity ->
          {:ok, updated} =
            Accounts.admin_update_identity(identity, %{"is_bot" => true, "force_bot" => true})

          admin_id = conn.assigns.current_identity.id
          Moderation.log(admin_id, "account.force_bot", "identity", id, %{})
          json(conn, %{id: updated.id, is_bot: updated.is_bot, force_bot: updated.force_bot})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def unforce_bot(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.moderate") do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity ->
          {:ok, updated} = Accounts.admin_update_identity(identity, %{"force_bot" => false})
          admin_id = conn.assigns.current_identity.id
          Moderation.log(admin_id, "account.unforce_bot", "identity", id, %{})
          json(conn, %{id: updated.id, is_bot: updated.is_bot, force_bot: updated.force_bot})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # --- Rate Limits (bot + user) ---

  def set_bot_rate_limit(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.moderate") do
      limit =
        case params["posts_per_hour"] do
          nil -> nil
          "null" -> nil
          val when is_binary(val) -> String.to_integer(val)
          val when is_integer(val) -> val
        end

      identity = Accounts.get_identity(id)

      cond do
        is_nil(identity) ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity.is_bot ->
          # Set on bot record
          case Hybridsocial.Repo.get(Hybridsocial.Accounts.Bot, id) do
            nil ->
              conn |> put_status(:not_found) |> json(%{error: "bot.not_found"})

            bot ->
              {:ok, updated} =
                bot |> Ecto.Changeset.change(posts_per_hour: limit) |> Hybridsocial.Repo.update()

              json(conn, %{
                identity_id: id,
                posts_per_hour: updated.posts_per_hour,
                type: "bot",
                global_default: Hybridsocial.Config.get("bot_posts_per_hour", 30)
              })
          end

        true ->
          limits = Map.put(identity.post_limits || %{}, "per_hour", limit)
          {:ok, _} = save_post_limits(identity, limits)

          json(conn, %{
            identity_id: id,
            posts_per_hour: limit,
            type: "user",
            global_default: PostRateLimit.instance_defaults().user.hour
          })
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # PUT /api/v1/admin/users/:id/search_indexing
  # Body: {blocked: true | false}. Keeps search engines off the profile and its
  # posts. The page itself stays viewable.
  def set_search_indexing(conn, %{"id" => id, "blocked" => blocked}) when is_boolean(blocked) do
    with :ok <- require_permission(conn, "users.moderate"),
         %{} = identity <- Accounts.get_identity(id),
         {:ok, updated} <-
           identity
           |> Ecto.Changeset.change(search_indexing_blocked: blocked)
           |> Hybridsocial.Repo.update() do
      ip = conn.remote_ip |> :inet.ntoa() |> to_string()

      Moderation.log(
        conn.assigns.current_identity.id,
        "user.search_indexing_set",
        "identity",
        id,
        %{blocked: blocked},
        ip
      )

      json(conn, %{identity_id: id, search_indexing_blocked: updated.search_indexing_blocked})
    else
      {:error, perm} when is_binary(perm) -> deny(conn, perm)
      nil -> conn |> put_status(:not_found) |> json(%{error: "account.not_found"})
    end
  end

  def set_search_indexing(conn, _params) do
    conn |> put_status(:unprocessable_entity) |> json(%{error: "search_indexing.invalid"})
  end

  # GET /api/v1/admin/post_limits/defaults
  def post_limit_defaults(conn, _params) do
    with :ok <- require_permission(conn, "users.moderate") do
      json(conn, PostRateLimit.instance_defaults())
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # PUT /api/v1/admin/users/:id/post_limits
  # Body: {per_minute, per_hour, per_day}. Each is a whole number, where 0 means
  # unlimited, or null to go back to the instance default.
  def set_post_limits(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.moderate"),
         {:ok, limits} <- parse_post_limits(params),
         %{} = identity <- Accounts.get_identity(id),
         {:ok, updated} <- save_post_limits(identity, limits) do
      ip = conn.remote_ip |> :inet.ntoa() |> to_string()

      Moderation.log(
        conn.assigns.current_identity.id,
        "user.post_limits_set",
        "identity",
        id,
        limits,
        ip
      )

      json(conn, %{identity_id: id, post_limits: updated.post_limits})
    else
      {:error, :invalid_post_limits} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "post_limits.invalid"})

      {:error, perm} when is_binary(perm) ->
        deny(conn, perm)

      nil ->
        conn |> put_status(:not_found) |> json(%{error: "account.not_found"})
    end
  end

  @post_limit_keys ~w(per_minute per_hour per_day)
  defp parse_post_limits(params) do
    limits = Map.take(params, @post_limit_keys)

    valid? =
      Enum.all?(limits, fn {_key, value} ->
        is_nil(value) or (is_integer(value) and value >= 0)
      end)

    if valid? do
      {:ok, limits |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()}
    else
      {:error, :invalid_post_limits}
    end
  end

  defp save_post_limits(identity, limits) do
    identity |> Ecto.Changeset.change(post_limits: limits) |> Hybridsocial.Repo.update()
  end

  def admin_create_promotion(conn, %{"identity_id" => identity_id} = params) do
    with :ok <- require_permission(conn, "settings.manage") do
      duration = parse_int(params["duration_days"], 0)

      case Hybridsocial.Promotions.admin_promote(identity_id, duration_days: duration) do
        {:ok, promo} ->
          promo = Hybridsocial.Repo.preload(promo, :identity)
          conn |> put_status(:created) |> json(serialize_promotion(promo))

        {:error, reason} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: inspect(reason)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def cancel_promotion(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "settings.manage") do
      case Hybridsocial.Promotions.admin_cancel_promotion(id) do
        {:ok, _} ->
          json(conn, %{status: "ok"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "promotion.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp serialize_promotion(promo) do
    %{
      id: promo.id,
      identity_id: promo.identity_id,
      status: promo.status,
      amount_cents: promo.amount_cents,
      currency: promo.currency,
      duration_days: promo.duration_days,
      starts_at: promo.starts_at,
      expires_at: promo.expires_at,
      payment_provider: promo.payment_provider,
      created_at: promo.inserted_at,
      account:
        case promo.identity do
          %Hybridsocial.Accounts.Identity{} = i ->
            %{
              id: i.id,
              handle: i.handle,
              display_name: i.display_name,
              avatar_url: HybridsocialWeb.Helpers.Account.remote_image(i.avatar_url)
            }

          _ ->
            nil
        end
    }
  end

  # --- Analytics ---

  def analytics_summary(conn, _params) do
    with :ok <- require_permission(conn, "settings.view") do
      json(conn, Hybridsocial.Analytics.summary())
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def analytics_user_growth(conn, params) do
    with :ok <- require_permission(conn, "settings.view") do
      days = parse_int(params["days"], 30)
      json(conn, %{data: Hybridsocial.Analytics.user_growth(days)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def analytics_post_volume(conn, params) do
    with :ok <- require_permission(conn, "settings.view") do
      days = parse_int(params["days"], 30)
      json(conn, %{data: Hybridsocial.Analytics.post_volume(days)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def analytics_federated_post_volume(conn, params) do
    with :ok <- require_permission(conn, "settings.view") do
      days = parse_int(params["days"], 30)
      json(conn, %{data: Hybridsocial.Analytics.federated_post_volume(days)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def analytics_active_users(conn, params) do
    with :ok <- require_permission(conn, "settings.view") do
      days = parse_int(params["days"], 30)

      # `total` is a distinct count across the whole window. The daily
      # buckets can't be summed to get it — a user active on ten days is
      # in ten buckets — and the chart header used to do exactly that.
      json(conn, %{
        data: Hybridsocial.Analytics.active_users(days),
        total: Hybridsocial.Analytics.active_users_distinct(days)
      })
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def analytics_reactions(conn, params) do
    with :ok <- require_permission(conn, "settings.view") do
      days = parse_int(params["days"], 30)
      json(conn, %{data: Hybridsocial.Analytics.reactions_per_day(days)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def analytics_follows(conn, params) do
    with :ok <- require_permission(conn, "settings.view") do
      days = parse_int(params["days"], 30)
      json(conn, %{data: Hybridsocial.Analytics.follows_per_day(days)})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # --- Queue Stats ---

  def queue_stats(conn, _params) do
    with :ok <- require_permission(conn, "settings.view") do
      json(conn, Hybridsocial.Admin.QueueStats.get_stats())
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  Federation delivery snapshot for the admin dashboard's Delivery Queue
  tab. Bundles three queries so the page renders in one round-trip:
  the queue numbers, last-hour throughput by activity type, and the
  top failing destination domains.
  """
  def federation_delivery(conn, _params) do
    with :ok <- require_permission(conn, "federation.view") do
      json(conn, %{
        queue: Hybridsocial.Federation.DeliveryStats.queue(),
        throughput: Hybridsocial.Federation.DeliveryStats.throughput(),
        top_failing: Hybridsocial.Federation.DeliveryStats.top_failing_destinations(10),
        latency: Hybridsocial.Federation.DeliveryStats.latency_per_peer(10)
      })
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  List failed federation deliveries (the dead-letter queue). Each row
  carries enough metadata for the admin UI to present a retry/drop
  decision: target domain, activity type, error, attempt count, and
  whether the activity body is still on the row (older rows from
  before the body column was added can't be retried).
  """
  def federation_dead_letters(conn, params) do
    with :ok <- require_permission(conn, "federation.view") do
      limit = clamp_limit(params["limit"])
      offset = parse_int(params["offset"], 0)

      json(conn, %{
        data: Hybridsocial.Federation.DeadLetters.list(limit: limit, offset: offset),
        total: Hybridsocial.Federation.DeadLetters.count(),
        # Whole-queue counts per domain, so a bulk drop can state how
        # many rows it will actually remove rather than how many the
        # current page happens to show.
        by_domain: Hybridsocial.Federation.DeadLetters.counts_by_domain(),
        disabled_domains:
          Enum.map(Hybridsocial.Federation.CircuitBreaker.list_disabled(), & &1.domain)
      })
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  Retry a single dead-letter delivery. Replays the stored activity
  body to the original inbox; updates the row's status to delivered
  on success or back to failed on failure.
  """
  def federation_retry_dead_letter(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "federation.manage") do
      case Hybridsocial.Federation.DeadLetters.retry(id) do
        {:ok, :delivered} ->
          json(conn, %{status: "delivered"})

        {:ok, :failed} ->
          conn |> put_status(:ok) |> json(%{status: "failed"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "dead_letter.not_found"})

        {:error, :body_not_available} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "dead_letter.body_not_available"})

        {:error, :actor_not_found} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "dead_letter.actor_not_found"})

        {:error, reason} ->
          conn |> put_status(:internal_server_error) |> json(%{error: to_string(reason)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  Bulk-retry every failed delivery for a given destination domain.
  Useful when a peer comes back online after an outage — one click
  flushes everything queued behind it.
  """
  def federation_retry_dead_letters_for_domain(conn, %{"domain" => domain}) do
    with :ok <- require_permission(conn, "federation.manage") do
      {ok, fail} = Hybridsocial.Federation.DeadLetters.retry_domain(domain)
      json(conn, %{delivered: ok, failed: fail})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  Permanently drop every failed delivery for a destination domain.

  The dead-letter list is paginated, so clearing a peer that has been
  down for weeks used to mean clicking Drop once per row across
  hundreds of pages. Audit-logged with the row count.
  """
  def federation_drop_dead_letters_for_domain(conn, %{"domain" => domain}) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id
      dropped = Hybridsocial.Federation.DeadLetters.drop_domain(domain)

      Moderation.log(admin_id, "federation.dead_letters_dropped", "domain", domain, %{
        domain: domain,
        dropped: dropped
      })

      json(conn, %{dropped: dropped})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  Preview the dead-follower sweep: verifies each candidate against its
  home server and reports the verdicts without changing anything.

  Each candidate costs a signed fetch (and sometimes a webfinger)
  against a foreign host, so this is not instant — the limit is
  deliberately small.
  """
  def federation_dead_actors(conn, params) do
    with :ok <- require_permission(conn, "federation.view") do
      limit = params["limit"] |> parse_int(25) |> min(100)

      json(conn, Hybridsocial.Federation.DeadActors.sweep(dry_run: true, limit: limit))
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  Run the dead-follower sweep for real: retires every candidate whose
  server proves it is gone (410, or 404 confirmed by a webfinger 404).
  Anything inconclusive is left untouched.
  """
  def federation_sweep_dead_actors(conn, params) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id
      limit = params["limit"] |> parse_int(25) |> min(100)

      # Each retirement audit-logs itself inside DeadActors.retire/3
      # (so the daily worker leaves a trail too); this records the run.
      result = Hybridsocial.Federation.DeadActors.sweep(limit: limit, admin_id: admin_id)

      Moderation.log(admin_id, "federation.dead_actors_swept", "federation", nil, %{
        checked: result.checked,
        retired: result.retired
      })

      json(conn, result)
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  List peers with outbound delivery switched off.
  """
  def federation_list_delivery_disabled(conn, _params) do
    with :ok <- require_permission(conn, "federation.view") do
      json(conn, %{data: Hybridsocial.Federation.CircuitBreaker.list_disabled()})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc """
  Stop delivering to a domain permanently — for peers that no longer
  exist. The circuit breaker always re-probes a dead host on an
  escalating backoff; this doesn't. Optionally clears the domain's
  dead letters in the same call (`drop_dead_letters`), which is the
  normal case: switching a peer off and leaving its failure backlog
  behind is never what an admin means.

  Outbound only. Inbound content decisions stay with instance policies.
  """
  def federation_disable_delivery(conn, %{"domain" => domain} = params) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id
      reason = params["reason"]

      :ok =
        Hybridsocial.Federation.CircuitBreaker.disable_delivery(domain,
          reason: reason,
          admin_id: admin_id
        )

      dropped =
        if params["drop_dead_letters"] in [true, "true"] do
          Hybridsocial.Federation.DeadLetters.drop_domain(domain)
        else
          0
        end

      Moderation.log(admin_id, "federation.delivery_disabled", "domain", domain, %{
        domain: domain,
        reason: reason,
        dropped: dropped
      })

      json(conn, %{domain: domain, delivery_disabled: true, dropped: dropped})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc "Resume delivering to a domain, clearing its breaker state too."
  def federation_enable_delivery(conn, %{"domain" => domain}) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id

      :ok = Hybridsocial.Federation.CircuitBreaker.enable_delivery(domain)

      Moderation.log(admin_id, "federation.delivery_enabled", "domain", domain, %{domain: domain})

      json(conn, %{domain: domain, delivery_disabled: false})
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  @doc "Permanently drop a dead-letter row without retrying."
  def federation_drop_dead_letter(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "federation.manage") do
      admin_id = conn.assigns.current_identity.id

      case Hybridsocial.Federation.DeadLetters.drop(id) do
        {:ok, _} ->
          Moderation.log(admin_id, "federation.dead_letter_dropped", "delivery", id, %{})

          json(conn, %{status: "dropped"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "dead_letter.not_found"})

        {:error, _} ->
          conn |> put_status(:internal_server_error) |> json(%{error: "dead_letter.drop_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # --- Ads Management ---

  def list_ads(conn, params) do
    with :ok <- require_permission(conn, "settings.view") do
      ads = Hybridsocial.Ads.list_ads(placement: params["placement"])

      json(conn, %{
        data:
          Enum.map(ads, fn a ->
            %{
              id: a.id,
              title: a.title,
              description: a.description,
              image_url: a.image_url,
              link_url: a.link_url,
              placement: a.placement,
              priority: a.priority,
              starts_at: a.starts_at,
              expires_at: a.expires_at,
              is_active: a.is_active,
              impressions: a.impressions,
              clicks: a.clicks,
              created_at: a.inserted_at
            }
          end)
      })
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def create_ad(conn, params) do
    with :ok <- require_permission(conn, "settings.manage") do
      attrs = Map.put(params, "created_by_id", conn.assigns.current_identity.id)

      case Hybridsocial.Ads.create_ad(attrs) do
        {:ok, ad} ->
          conn |> put_status(:created) |> json(%{id: ad.id, title: ad.title})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "ad.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def update_ad(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "settings.manage") do
      case Hybridsocial.Ads.update_ad(id, params) do
        {:ok, _} ->
          json(conn, %{status: "ok"})

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "ad.not_found"})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "ad.failed", details: format_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def delete_ad(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "settings.manage") do
      case Hybridsocial.Ads.delete_ad(id) do
        {:ok, _} -> json(conn, %{status: "ok"})
        {:error, :not_found} -> conn |> put_status(:not_found) |> json(%{error: "ad.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def toggle_ad(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "settings.manage") do
      case Hybridsocial.Ads.toggle_ad(id) do
        {:ok, ad} -> json(conn, %{id: ad.id, is_active: ad.is_active})
        {:error, :not_found} -> conn |> put_status(:not_found) |> json(%{error: "ad.not_found"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  # ── Admin User Management ─────────────────────────────────────────

  @valid_tiers ~w(free verified_starter verified_creator verified_pro)

  def edit_user_profile(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.edit") do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        identity ->
          profile_attrs =
            params
            |> Map.take(["display_name", "bio", "avatar_url", "header_url"])

          case Accounts.admin_update_identity(identity, profile_attrs) do
            {:ok, updated} ->
              admin_id = conn.assigns.current_identity.id
              Moderation.log(admin_id, "account.profile_edited", "identity", id, profile_attrs)
              json(conn, %{data: serialize_account(updated)})

            {:error, changeset} ->
              conn
              |> put_status(:unprocessable_entity)
              |> json(%{
                error: "account.profile_update_failed",
                details: changeset_errors(changeset)
              })
          end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def reset_user_password(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage"),
         :ok <- require_power_over(conn, id) do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        _identity ->
          new_password =
            :crypto.strong_rand_bytes(15)
            |> Base.url_encode64(padding: false)
            |> binary_part(0, 20)

          case Accounts.admin_force_password(id, new_password) do
            {:ok, _user} ->
              admin_id = conn.assigns.current_identity.id
              Moderation.log(admin_id, "account.password_reset", "identity", id, %{})
              json(conn, %{password: new_password})

            {:error, :not_found} ->
              conn
              |> put_status(:not_found)
              |> json(%{
                error: "account.no_login",
                message:
                  "This identity has no email/password on file — likely a subaccount (bot/page/group) whose parent user owns the credentials."
              })

            {:error, changeset} ->
              conn
              |> put_status(:unprocessable_entity)
              |> json(%{
                error: "account.password_reset_failed",
                details: changeset_errors(changeset)
              })
          end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def view_user_email(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage") do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        _identity ->
          case Accounts.get_user_by_identity(id) do
            nil ->
              conn
              |> put_status(:not_found)
              |> json(%{
                error: "account.no_login",
                message:
                  "This identity has no email/password on file — likely a subaccount (bot/page/group) whose parent user owns the credentials."
              })

            user ->
              admin_id = conn.assigns.current_identity.id
              Moderation.log(admin_id, "account.email_viewed", "identity", id, %{})
              json(conn, %{email: user.email})
          end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def change_user_email(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.manage"),
         :ok <- require_power_over(conn, id) do
      new_email = params["email"]

      if is_nil(new_email) or new_email == "" do
        conn |> put_status(:bad_request) |> json(%{error: "email.required"})
      else
        case Accounts.get_identity(id) do
          nil ->
            conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

          _identity ->
            case Accounts.admin_change_email(id, new_email) do
              {:ok, _user} ->
                admin_id = conn.assigns.current_identity.id

                Moderation.log(admin_id, "account.email_changed", "identity", id, %{
                  new_email: new_email
                })

                json(conn, %{status: "ok", email: new_email})

              {:error, :not_found} ->
                conn
                |> put_status(:not_found)
                |> json(%{
                  error: "account.no_login",
                  message:
                    "This identity has no email/password on file — likely a subaccount (bot/page/group) whose parent user owns the credentials."
                })

              {:error, changeset} ->
                conn
                |> put_status(:unprocessable_entity)
                |> json(%{
                  error: "account.email_change_failed",
                  details: changeset_errors(changeset)
                })
            end
        end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def disable_user_2fa(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage"),
         :ok <- require_power_over(conn, id) do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        _identity ->
          case Accounts.admin_disable_2fa(id) do
            {:ok, _user} ->
              admin_id = conn.assigns.current_identity.id
              Moderation.log(admin_id, "account.2fa_disabled", "identity", id, %{})
              json(conn, %{status: "ok"})

            {:error, :not_found} ->
              conn
              |> put_status(:not_found)
              |> json(%{
                error: "account.no_login",
                message:
                  "This identity has no email/password on file — likely a subaccount (bot/page/group) whose parent user owns the credentials."
              })

            {:error, _} ->
              conn
              |> put_status(:unprocessable_entity)
              |> json(%{error: "account.2fa_disable_failed"})
          end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def confirm_user_email(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage") do
      case Accounts.admin_confirm_email(id) do
        {:ok, :already_confirmed} ->
          json(conn, %{status: "already_confirmed"})

        {:ok, user} ->
          admin_id = conn.assigns.current_identity.id
          Moderation.log(admin_id, "account.email_confirmed_by_admin", "identity", id, %{})
          json(conn, %{status: "ok", confirmed_at: user.confirmed_at})

        {:error, :not_found} ->
          conn
          |> put_status(:not_found)
          |> json(%{
            error: "account.no_login",
            message:
              "This identity has no email/password on file — confirmation does not apply to remote or subaccount identities."
          })

        {:error, _} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "account.confirm_email_failed"})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def send_user_password_reset_email(conn, %{"id" => id}) do
    with :ok <- require_permission(conn, "users.manage") do
      case Accounts.get_identity(id) do
        nil ->
          conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

        _identity ->
          case Accounts.admin_send_password_reset_email(id) do
            {:ok, :sent} ->
              admin_id = conn.assigns.current_identity.id

              Moderation.log(
                admin_id,
                "account.password_reset_email_sent",
                "identity",
                id,
                %{}
              )

              json(conn, %{status: "ok"})

            {:error, :not_found} ->
              conn
              |> put_status(:not_found)
              |> json(%{error: "account.email_not_on_file"})

            {:error, :email_not_configured} ->
              conn
              |> put_status(:unprocessable_entity)
              |> json(%{
                error: "email.not_configured",
                message:
                  "Email delivery is not configured on this instance. Set SMTP or Resend credentials under Admin → Email."
              })

            {:error, {:delivery_failed, reason}} ->
              conn
              |> put_status(:bad_gateway)
              |> json(%{
                error: "email.delivery_failed",
                message:
                  "The mail server rejected the send: #{inspect(reason)}. Check Admin → Email configuration."
              })
          end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def change_user_tier(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.manage") do
      tier = params["tier"]

      if tier in @valid_tiers do
        case Accounts.get_identity(id) do
          nil ->
            conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

          identity ->
            old_tier = identity.verification_tier

            case Accounts.admin_update_identity(identity, %{"verification_tier" => tier}) do
              {:ok, updated} ->
                admin_id = conn.assigns.current_identity.id
                Moderation.log(admin_id, "account.tier_changed", "identity", id, %{tier: tier})
                # Revoking a verified badge notifies the account owner with the
                # reason and the appeal window (a no-op for grants/upgrades).
                Moderation.open_badge_takedown(id, admin_id, old_tier, tier, params["reason"])
                json(conn, %{data: serialize_account(updated)})

              {:error, _} ->
                conn
                |> put_status(:unprocessable_entity)
                |> json(%{error: "account.tier_update_failed"})
            end
        end
      else
        conn
        |> put_status(:bad_request)
        |> json(%{error: "tier.invalid", valid_tiers: @valid_tiers})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def admin_create_user(conn, params) do
    with :ok <- require_permission(conn, "users.manage") do
      admin_id = conn.assigns.current_identity.id

      attrs = %{
        "handle" => params["handle"],
        "email" => params["email"],
        "password" => params["password"],
        "password_confirmation" => params["password_confirmation"] || params["password"],
        "display_name" => params["display_name"],
        "bio" => params["bio"],
        "auto_confirm" => params["auto_confirm"]
      }

      case Accounts.admin_create_user(attrs) do
        {:ok, identity} ->
          # Optional roles array — names of roles to assign on creation.
          # Failures here don't roll back the user; admins can assign via
          # the existing Manage Roles UI if anything's off.
          roles = List.wrap(params["roles"]) |> Enum.filter(&is_binary/1)

          assigned =
            Enum.reduce(roles, [], fn role_name, acc ->
              with :ok <- require_power_of_role(conn, role_name),
                   {:ok, _} <- RBAC.assign_role(identity.id, role_name, admin_id) do
                [role_name | acc]
              else
                _ -> acc
              end
            end)

          Moderation.log(admin_id, "account.admin_created", "identity", identity.id, %{
            handle: identity.handle,
            roles: assigned,
            auto_confirmed: attrs["auto_confirm"] == true or attrs["auto_confirm"] == "true"
          })

          # Re-fetch so is_admin reflects any role sync that just happened.
          fresh = Accounts.get_identity(identity.id)

          conn
          |> put_status(:created)
          |> json(%{data: serialize_account(fresh), assigned_roles: assigned})

        {:error, changeset} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "account.create_failed", details: changeset_errors(changeset)})
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def set_admin(conn, %{"id" => id} = params) do
    # Only owner-level users can change admin flags
    current_identity = conn.assigns.current_identity

    unless RBAC.has_permission?(current_identity.id, "owner") do
      conn |> put_status(:forbidden) |> json(%{error: "permission.denied", required: "owner"})
    else
      is_admin = params["is_admin"]

      is_admin =
        cond do
          is_boolean(is_admin) -> is_admin
          is_admin == "true" -> true
          is_admin == "false" -> false
          true -> nil
        end

      if is_nil(is_admin) do
        conn |> put_status(:bad_request) |> json(%{error: "is_admin.required"})
      else
        case Accounts.get_identity(id) do
          nil ->
            conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

          identity ->
            case Accounts.admin_update_identity(identity, %{"is_admin" => is_admin}) do
              {:ok, updated} ->
                Moderation.log(current_identity.id, "account.admin_changed", "identity", id, %{
                  is_admin: is_admin
                })

                json(conn, %{data: serialize_account(updated)})

              {:error, _} ->
                conn
                |> put_status(:unprocessable_entity)
                |> json(%{error: "account.admin_update_failed"})
            end
        end
      end
    end
  end

  def assign_user_role(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.manage"),
         :ok <- require_power_of_role(conn, params["role"]) do
      role_name = params["role"]

      if is_nil(role_name) or role_name == "" do
        conn |> put_status(:bad_request) |> json(%{error: "role.required"})
      else
        case Accounts.get_identity(id) do
          nil ->
            conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

          _identity ->
            admin_id = conn.assigns.current_identity.id

            case RBAC.assign_role(id, role_name, admin_id) do
              {:ok, _} ->
                Moderation.log(admin_id, "account.role_assigned", "identity", id, %{
                  role: role_name
                })

                json(conn, %{status: "ok", role: role_name})

              {:error, :not_found} ->
                conn |> put_status(:not_found) |> json(%{error: "role.not_found"})

              {:error, changeset} ->
                conn
                |> put_status(:unprocessable_entity)
                |> json(%{error: "role.assign_failed", details: changeset_errors(changeset)})
            end
        end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  def remove_user_role(conn, %{"id" => id} = params) do
    with :ok <- require_permission(conn, "users.manage"),
         :ok <- require_power_of_role(conn, params["role"]) do
      role_name = params["role"]

      if is_nil(role_name) or role_name == "" do
        conn |> put_status(:bad_request) |> json(%{error: "role.required"})
      else
        case Accounts.get_identity(id) do
          nil ->
            conn |> put_status(:not_found) |> json(%{error: "account.not_found"})

          _identity ->
            admin_id = conn.assigns.current_identity.id

            case RBAC.revoke_role(id, role_name, admin_id) do
              {:ok, _} ->
                Moderation.log(admin_id, "account.role_removed", "identity", id, %{
                  role: role_name
                })

                json(conn, %{status: "ok", role: role_name})

              {:error, :not_found} ->
                conn |> put_status(:not_found) |> json(%{error: "role.not_found"})

              {:error, reason} ->
                conn
                |> put_status(:unprocessable_entity)
                |> json(%{error: "role.remove_failed", details: inspect(reason)})
            end
        end
      end
    else
      {:error, perm} -> deny(conn, perm)
    end
  end

  defp changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
