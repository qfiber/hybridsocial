defmodule HybridsocialWeb.Api.V1.AuthController do
  use HybridsocialWeb, :controller

  alias Hybridsocial.Accounts
  alias Hybridsocial.Auth
  alias Hybridsocial.Moderation

  @otp_token_namespace "login otp pending"
  # The website's prompt gives 60 seconds; this leaves room for slower clients.
  @otp_token_max_age 300

  # Refresh token of another account signed in in this browser, one cookie each.
  @parked_cookie "hs_account_"
  @parked_path "/api/v1/auth"

  def register(conn, params) do
    case Accounts.register_user(params) do
      # Answered like a new account, so that signing up doesn't tell who has one.
      # The address's owner gets an email about it.
      {:error, {:email_taken, identity}} ->
        render_registered(conn, identity)

      {:ok, identity} ->
        Moderation.log(
          identity.id,
          "auth.register",
          "identity",
          identity.id,
          %{handle: identity.handle},
          get_client_ip(conn)
        )

        Moderation.fire_webhook("user.registered", %{
          id: identity.id,
          handle: identity.handle,
          display_name: identity.display_name,
          created_at: identity.inserted_at
        })

        render_registered(conn, identity)

      {:error, :registration_closed} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "auth.registration_closed"})

      {:error, :pow_required} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "auth.pow_required"})

      {:error, :captcha_failed} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "auth.captcha_failed"})

      {:error, :email_domain_banned} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "auth.email_domain_banned"})

      {:error, :handle_reserved} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "auth.handle_reserved"})

      {:error, :invite_required} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "auth.invite_required"})

      {:error, :invalid_invite_code} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "auth.invalid_invite_code"})

      {:error, :invite_disabled} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "auth.invite_disabled"})

      {:error, :invite_expired} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "auth.invite_expired"})

      {:error, :invite_max_uses_reached} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "auth.invite_max_uses_reached"})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation.failed", details: format_errors(changeset)})
    end
  end

  defp render_registered(conn, identity) do
    conn
    |> put_status(:created)
    |> json(%{
      id: identity.id,
      handle: identity.handle,
      display_name: identity.display_name,
      message: "account.confirmation_required"
    })
  end

  def login(conn, %{"email" => email, "password" => password} = params) do
    # Gate on PoW + captcha (when enabled) before touching credentials, so
    # login is as bot-resistant as signup/recovery — blunts credential
    # stuffing and password brute-force before it reaches the auth path.
    case Accounts.check_bot_gates(params) do
      :ok ->
        do_login(conn, email, password)

      {:error, :pow_required} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.pow_required"})

      {:error, _captcha} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.captcha_failed"})
    end
  end

  defp do_login(conn, email, password) do
    session_info = get_session_info(conn)

    case Auth.login_with_session(email, password, session_info) do
      {:ok, tokens} ->
        Moderation.log(
          tokens.identity_id,
          "auth.login",
          "identity",
          tokens.identity_id,
          %{method: "password"},
          get_client_ip(conn)
        )

        conn
        |> set_auth_cookies(tokens)
        |> put_status(:ok)
        |> json(tokens)

      {:error, :otp_required, identity_id, factors} ->
        conn
        |> put_status(:ok)
        |> json(%{
          otp_required: true,
          # "totp": send the code to /auth/2fa/login. "security_key": go through
          # /auth/webauthn/login, which takes the key in place of the password.
          methods: factors,
          identity_id: identity_id,
          # Proof that the password was right, for the second step.
          otp_token:
            Phoenix.Token.sign(HybridsocialWeb.Endpoint, @otp_token_namespace, identity_id)
        })

      {:error, :invalid_credentials} ->
        Moderation.log(nil, "auth.login_failed", nil, nil, %{email: email}, get_client_ip(conn))

        conn
        |> put_status(:unauthorized)
        |> json(%{error: "auth.invalid_credentials"})

      {:error, :email_not_confirmed, identity_id} ->
        Moderation.log(
          identity_id,
          "auth.login_blocked",
          "identity",
          identity_id,
          %{reason: "email_not_confirmed"},
          get_client_ip(conn)
        )

        conn
        |> put_status(:forbidden)
        |> json(%{error: "auth.email_not_confirmed", identity_id: identity_id})

      {:error, :awaiting_approval} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.awaiting_approval"})

      {:error, :account_suspended} ->
        Moderation.log(
          nil,
          "auth.login_failed",
          nil,
          nil,
          %{email: email, reason: "suspended"},
          get_client_ip(conn)
        )

        conn
        |> put_status(:unauthorized)
        |> json(%{error: "auth.invalid_credentials"})

      {:error, :account_deleted} ->
        Moderation.log(
          nil,
          "auth.login_failed",
          nil,
          nil,
          %{email: email, reason: "deleted"},
          get_client_ip(conn)
        )

        conn
        |> put_status(:unauthorized)
        |> json(%{error: "auth.invalid_credentials"})
    end
  end

  def refresh(conn, params) do
    conn = Plug.Conn.fetch_cookies(conn)

    # Prefer body token (explicit), fall back to httpOnly cookie (implicit)
    refresh_token =
      case params["refresh_token"] do
        token when is_binary(token) and byte_size(token) > 0 -> token
        _ -> conn.cookies["hs_refresh"]
      end

    if is_nil(refresh_token) or refresh_token == "" do
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "auth.invalid_refresh_token"})
    else
      session_info = get_session_info(conn)

      case Auth.refresh(refresh_token, session_info) do
        {:ok, tokens} ->
          conn
          |> set_auth_cookies(tokens)
          |> put_status(:ok)
          |> json(tokens)

        {:error, :invalid_refresh_token} ->
          conn
          |> put_status(:unauthorized)
          |> json(%{error: "auth.invalid_refresh_token"})
      end
    end
  end

  def logout(conn, _params) do
    identity = conn.assigns[:current_identity]
    if token = conn.assigns[:current_token], do: Auth.logout(token)

    # The access token lasts 15 minutes, so it has often expired by now. Without
    # this the session would stay open for its full 90 days.
    if refresh_token = conn.cookies["hs_refresh"], do: Auth.logout_refresh(refresh_token)

    if identity do
      Moderation.log(
        identity.id,
        "auth.logout",
        "identity",
        identity.id,
        %{},
        get_client_ip(conn)
      )
    end

    conn
    |> clear_auth_cookies()
    |> put_status(:ok)
    |> json(%{message: "auth.logged_out", other_accounts: parked_accounts(conn)})
  end

  @doc """
  POST /api/v1/auth/accounts/:id/switch: continue as another account that is
  signed in in this browser. The current one stays signed in.
  """
  def switch_account(conn, %{"id" => id}) do
    with token when is_binary(token) <- conn.req_cookies[@parked_cookie <> id],
         {:ok, %{identity_id: ^id} = tokens} <- Auth.refresh(token, get_session_info(conn)) do
      conn
      |> set_auth_cookies(tokens)
      |> json(%{identity_id: id, expires_in: tokens.expires_in})
    else
      _ -> conn |> put_status(:unauthorized) |> json(%{error: "auth.invalid_refresh_token"})
    end
  end

  @doc "DELETE /api/v1/auth/accounts/:id: sign another account out of this browser."
  def forget_account(conn, %{"id" => id}) do
    case conn.req_cookies[@parked_cookie <> id] do
      nil ->
        send_resp(conn, :no_content, "")

      token ->
        Auth.logout_refresh(token)
        conn |> unpark(id) |> send_resp(:no_content, "")
    end
  end

  def confirm(conn, %{"token" => token}) do
    case Accounts.confirm_user(token) do
      {:ok, _user} ->
        conn
        |> put_status(:ok)
        |> json(%{message: "account.confirmed"})

      {:error, :invalid_token} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "auth.invalid_confirmation_token"})
    end
  end

  def confirm_email_change(conn, %{"token" => token}) when is_binary(token) do
    case Accounts.confirm_email_change(token) do
      {:ok, _user} ->
        json(conn, %{message: "account.email_changed"})

      {:error, :token_expired} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "account.email_change_expired"})

      {:error, :email_taken} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "account.email_taken"})

      {:error, _} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "account.email_change_invalid"})
    end
  end

  def confirm_email_change(conn, _),
    do: conn |> put_status(:bad_request) |> json(%{error: "account.email_change_invalid"})

  # Re-send the confirmation email for an unconfirmed account. Non-committal
  # response (never reveals whether the address exists); abuse is bounded by
  # the per-IP rate limit on this path.
  def resend_confirmation(conn, %{"email" => email}) when is_binary(email) do
    Accounts.resend_confirmation_email(email)
    json(conn, %{message: "auth.confirmation_resent"})
  end

  def resend_confirmation(conn, _),
    do: conn |> put_status(:bad_request) |> json(%{error: "auth.email_required"})

  def me(conn, _params) do
    identity = conn.assigns.current_identity
    identity = Hybridsocial.Repo.preload(identity, :user)

    roles = Hybridsocial.Auth.RBAC.get_roles(identity.id)
    permissions = Hybridsocial.Auth.RBAC.get_permissions(identity.id)

    conn
    |> put_status(:ok)
    |> json(%{
      id: identity.id,
      type: HybridsocialWeb.Helpers.Account.api_type(identity.type),
      handle: identity.handle,
      display_name: identity.display_name,
      bio: identity.bio,
      avatar_url: HybridsocialWeb.Helpers.Account.remote_image(identity.avatar_url),
      header_url: HybridsocialWeb.Helpers.Account.remote_image(identity.header_url),
      is_locked: identity.is_locked,
      is_bot: identity.is_bot,
      is_admin: identity.is_admin,
      show_badge: identity.show_badge,
      hide_follow_counts: identity.hide_follow_counts,
      auto_delete_after_months: identity.auto_delete_after_months,
      # Owner-only settings the settings pages read back; without them a
      # save re-sends the client default over the stored choice.
      discoverable: identity.discoverable,
      allow_unfurl: identity.allow_unfurl,
      allow_group_invites: identity.allow_group_invites,
      allow_page_invites: identity.allow_page_invites,
      also_known_as: identity.also_known_as || [],
      followers_count: Hybridsocial.Social.followers_count(identity.id),
      following_count: Hybridsocial.Social.following_count(identity.id),
      badges: Hybridsocial.Badges.instance_badges(identity),
      onboarded_at: identity.onboarded_at,
      birthday: identity.birthday,
      location: identity.location,
      profile_fields: profile_fields_for(identity),
      verification_tier: Hybridsocial.Premium.TierLimits.get_tier(identity),
      limits: Hybridsocial.Premium.TierLimits.limits_for(identity),
      post_expiry_bounds: Hybridsocial.Social.Posts.post_expiry_bounds(),
      trust_level: identity.trust_level,
      trust_restrictions: Hybridsocial.Accounts.Trust.trust_restrictions(identity),
      roles: roles,
      permissions: permissions,
      created_at: identity.inserted_at,
      email: identity.user && identity.user.email,
      # Requested but not yet confirmed (Settings > Account).
      pending_email: identity.user && identity.user.pending_email,
      confirmed: identity.user && identity.user.confirmed_at != nil,
      two_factor_enabled: identity.user && identity.user.otp_enabled,
      # Either an authenticator app or a registered security key
      # satisfies the staff 2FA gate, so the frontend banner / sudo
      # gate need both signals to decide what to ask for.
      security_keys_enabled: Hybridsocial.Auth.Webauthn.has_credentials?(identity.id),
      locale: identity.user && identity.user.locale,
      default_visibility: identity.user && identity.user.default_visibility,
      preferences: (identity.user && identity.user.preferences) || %{}
    })
  end

  # Mirror of AccountController.profile_fields_from/1 — same shape so
  # /auth/me and /accounts/:id stay consistent for the client.
  defp profile_fields_for(%{metadata: %{} = meta}) do
    case Map.get(meta, "profile_fields") do
      list when is_list(list) ->
        Enum.map(list, fn
          %{"name" => n, "value" => v} -> %{name: to_string(n), value: to_string(v)}
          %{name: n, value: v} -> %{name: to_string(n), value: to_string(v)}
          _ -> nil
        end)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp profile_fields_for(_), do: []

  # --- 2FA endpoints ---

  def setup_2fa(conn, _params) do
    identity_id = conn.assigns.current_identity.id

    case Accounts.setup_2fa(identity_id) do
      {:ok, %{secret: secret, uri: uri}} ->
        conn
        |> put_status(:ok)
        |> json(%{secret: secret, uri: uri})

      {:error, :already_enabled} ->
        conn |> put_status(:conflict) |> json(%{error: "2fa.already_enabled"})

      {:error, _reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "2fa.setup_failed"})
    end
  end

  def verify_2fa(conn, %{"code" => code}) do
    identity_id = conn.assigns.current_identity.id

    case Accounts.enable_2fa(identity_id, code) do
      {:ok, _user} ->
        Moderation.log(
          identity_id,
          "auth.2fa_enabled",
          "identity",
          identity_id,
          %{},
          get_client_ip(conn)
        )

        conn
        |> put_status(:ok)
        |> json(%{message: "2fa.enabled"})

      {:error, :invalid_code} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "2fa.invalid_code"})

      {:error, :too_many_attempts} ->
        conn
        |> put_status(:too_many_requests)
        |> json(%{error: "rate_limit.exceeded"})

      {:error, _reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "2fa.verify_failed"})
    end
  end

  def disable_2fa(conn, %{"code" => code}) do
    identity_id = conn.assigns.current_identity.id

    case Accounts.disable_2fa(identity_id, code) do
      {:ok, _user} ->
        Moderation.log(
          identity_id,
          "auth.2fa_disabled",
          "identity",
          identity_id,
          %{},
          get_client_ip(conn)
        )

        conn
        |> put_status(:ok)
        |> json(%{message: "2fa.disabled"})

      {:error, :invalid_code} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "2fa.invalid_code"})

      {:error, :too_many_attempts} ->
        conn
        |> put_status(:too_many_requests)
        |> json(%{error: "rate_limit.exceeded"})

      {:error, _reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "2fa.disable_failed"})
    end
  end

  def login_with_otp(conn, %{"otp_token" => otp_token, "code" => code}) do
    case Phoenix.Token.verify(HybridsocialWeb.Endpoint, @otp_token_namespace, otp_token,
           max_age: @otp_token_max_age
         ) do
      {:ok, identity_id} ->
        finish_otp_login(conn, identity_id, code)

      {:error, _} ->
        conn
        |> put_status(:unauthorized)
        |> json(%{error: "2fa.login_expired"})
    end
  end

  def login_with_otp(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "2fa.login_expired"})
  end

  defp finish_otp_login(conn, identity_id, code) do
    session_info = get_session_info(conn)

    case Auth.login_with_otp_session(identity_id, code, session_info) do
      {:ok, tokens} ->
        Moderation.log(
          identity_id,
          "auth.login_2fa",
          "identity",
          identity_id,
          %{},
          get_client_ip(conn)
        )

        conn
        |> set_auth_cookies(tokens)
        |> put_status(:ok)
        |> json(tokens)

      {:error, :invalid_code} ->
        conn
        |> put_status(:unauthorized)
        |> json(%{error: "2fa.invalid_code"})

      {:error, :too_many_attempts} ->
        conn
        |> put_status(:too_many_requests)
        |> json(%{error: "rate_limit.exceeded"})

      {:error, :email_not_confirmed, ident_id} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "auth.email_not_confirmed", identity_id: ident_id})

      {:error, :awaiting_approval} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.awaiting_approval"})

      {:error, _reason} ->
        conn
        |> put_status(:unauthorized)
        |> json(%{error: "auth.invalid_credentials"})
    end
  end

  # --- Password Reset ---

  def password_reset(conn, %{"email" => email} = params) do
    # PoW + captcha are enforced inside request_password_reset (same gates as
    # signup/recovery). Surface gate failures; otherwise always return the
    # non-committal "sent" message so a caller can't enumerate accounts.
    case Accounts.request_password_reset(params) do
      {:error, :pow_required} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.pow_required"})

      {:error, reason}
      when reason in [
             :captcha_failed,
             :captcha_service_unavailable,
             :captcha_parse_error,
             :missing_token
           ] ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.captcha_failed"})

      _ ->
        Moderation.log(
          nil,
          "auth.password_reset_requested",
          nil,
          nil,
          %{email: email},
          get_client_ip(conn)
        )

        json(conn, %{message: "auth.reset_email_sent"})
    end
  end

  def password_change(conn, %{
        "token" => token,
        "password" => password,
        "password_confirmation" => confirmation
      }) do
    token |> Accounts.reset_password(password, confirmation) |> render_password_change(conn)
  end

  def password_change(
        %{assigns: %{current_identity: identity}} = conn,
        %{"current_password" => current, "new_password" => new}
      ) do
    identity.id
    |> Accounts.change_password(current, new, conn.assigns.current_token)
    |> render_password_change(conn)
  end

  def password_change(conn, %{"current_password" => _}),
    do: conn |> put_status(:unauthorized) |> json(%{error: "auth.unauthorized"})

  def password_change(conn, _params),
    do: conn |> put_status(:bad_request) |> json(%{error: "validation.failed"})

  defp render_password_change(result, conn) do
    case result do
      {:ok, user} ->
        Moderation.log(
          user.identity_id,
          "auth.password_changed",
          "identity",
          user.identity_id,
          %{},
          get_client_ip(conn)
        )

        json(conn, %{message: "auth.password_changed"})

      {:error, :invalid_token} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "auth.invalid_reset_token"})

      {:error, :token_expired} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "auth.reset_token_expired"})

      {:error, :invalid_password} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.invalid_password"})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation.failed", details: format_errors(changeset)})
    end
  end

  # --- Account recovery (two-step) ---

  @recover_token_namespace "recovery-v1"
  @recover_token_max_age 600

  @doc """
  POST /api/v1/auth/recover/validate — step 1.

  Body: {handle, recovery_code, otp_code, current_email}
        plus {pow_prefix, pow_nonce} and {cf_turnstile_token} if
        the instance has PoW / Turnstile enabled.

  All four matching factors must match and all enabled anti-abuse
  gates must pass. On success returns a short-lived signed
  `recovery_token` that the client must present to step 2 within
  10 minutes.
  """
  def recover_validate(
        conn,
        %{
          "handle" => handle,
          "recovery_code" => _code,
          "otp_code" => _otp,
          "current_email" => _current_email
        } = params
      ) do
    case Accounts.validate_recovery_factors(params) do
      {:ok, identity} ->
        token =
          Phoenix.Token.sign(
            HybridsocialWeb.Endpoint,
            @recover_token_namespace,
            identity.id
          )

        Moderation.log(
          identity.id,
          "auth.recover_validated",
          "identity",
          identity.id,
          %{handle: handle},
          get_client_ip(conn)
        )

        json(conn, %{
          status: "ok",
          recovery_token: token,
          expires_in: @recover_token_max_age
        })

      {:error, :pow_required} ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.pow_required"})

      {:error, reason}
      when reason in [
             :captcha_failed,
             :captcha_service_unavailable,
             :captcha_parse_error,
             :missing_token
           ] ->
        conn |> put_status(:forbidden) |> json(%{error: "auth.captcha_failed"})

      {:error, :invalid_credentials} ->
        Moderation.log(
          nil,
          "auth.recover_validate_failed",
          nil,
          nil,
          %{handle: handle},
          get_client_ip(conn)
        )

        conn
        |> put_status(:unauthorized)
        |> json(%{error: "auth.invalid_recovery"})

      {:error, reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "auth.recovery_failed", reason: inspect(reason)})
    end
  end

  def recover_validate(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{
      error: "validation.failed",
      required: ~w(handle recovery_code otp_code current_email)
    })
  end

  @doc """
  POST /api/v1/auth/recover/complete — step 2.

  Body: {recovery_token, new_email, new_password, new_password_confirmation}

  Consumes the token issued by step 1, applies the password + email
  reset, revokes all sessions, rotates the recovery code, and
  returns the new code.
  """
  def recover_complete(conn, %{
        "recovery_token" => token,
        "new_email" => new_email,
        "new_password" => new_password,
        "new_password_confirmation" => new_password_confirmation
      })
      when is_binary(token) and is_binary(new_email) and is_binary(new_password) and
             is_binary(new_password_confirmation) do
    case Phoenix.Token.verify(
           HybridsocialWeb.Endpoint,
           @recover_token_namespace,
           token,
           max_age: @recover_token_max_age
         ) do
      {:ok, identity_id} ->
        finish_recovery(conn, identity_id, new_email, new_password, new_password_confirmation)

      {:error, :expired} ->
        conn |> put_status(:unauthorized) |> json(%{error: "recovery.token_expired"})

      {:error, _reason} ->
        conn |> put_status(:unauthorized) |> json(%{error: "recovery.token_invalid"})
    end
  end

  def recover_complete(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{
      error: "validation.failed",
      required: ~w(recovery_token new_email new_password new_password_confirmation)
    })
  end

  defp finish_recovery(conn, identity_id, new_email, new_password, new_password_confirmation) do
    case Accounts.complete_recovery(
           identity_id,
           new_email,
           new_password,
           new_password_confirmation
         ) do
      {:ok, new_code, identity} ->
        Moderation.log(
          identity.id,
          "auth.recovered",
          "identity",
          identity.id,
          %{handle: identity.handle},
          get_client_ip(conn)
        )

        json(conn, %{
          status: "ok",
          message: "auth.recovered",
          new_recovery_code: new_code
        })

      {:error, :not_found} ->
        conn |> put_status(:unauthorized) |> json(%{error: "recovery.token_invalid"})

      {:error, :invalid_input, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "validation.failed", details: format_errors(changeset)})

      {:error, reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "auth.recovery_failed", reason: inspect(reason)})
    end
  end

  # --- PoW Challenge ---

  def pow_challenge(conn, _params) do
    challenge = Hybridsocial.Auth.PoW.generate_challenge()
    json(conn, %{challenge: challenge.prefix, difficulty: challenge.difficulty})
  end

  defp get_session_info(conn) do
    %{
      ip_address: get_client_ip(conn),
      user_agent: List.first(Plug.Conn.get_req_header(conn, "user-agent"))
    }
  end

  defp get_client_ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()

  defp set_auth_cookies(conn, tokens) do
    access_token = tokens.access_token || tokens[:access_token]
    refresh_token = tokens.refresh_token || tokens[:refresh_token]

    secure = conn.scheme == :https
    access_ttl = Hybridsocial.Auth.Token.access_token_ttl()
    refresh_ttl = Hybridsocial.Auth.Token.refresh_token_ttl()

    conn
    |> park_current_session(tokens.identity_id)
    |> unpark(tokens.identity_id)
    |> put_resp_cookie("hs_access", access_token,
      http_only: true,
      secure: secure,
      same_site: "Lax",
      path: "/",
      max_age: access_ttl
    )
    |> put_resp_cookie("hs_refresh", refresh_token,
      http_only: true,
      secure: secure,
      same_site: "Lax",
      path: "/",
      max_age: refresh_ttl
    )
  end

  # Another account was signed in: keep its session, so that people can switch back.
  defp park_current_session(conn, new_identity_id) do
    conn = Plug.Conn.fetch_cookies(conn)

    with token when is_binary(token) <- conn.req_cookies["hs_refresh"],
         id when is_binary(id) and id != new_identity_id <- Auth.refresh_token_owner(token) do
      put_resp_cookie(conn, @parked_cookie <> id, token,
        http_only: true,
        secure: conn.scheme == :https,
        same_site: "Lax",
        path: @parked_path,
        max_age: Hybridsocial.Auth.Token.refresh_token_ttl()
      )
    else
      _ -> conn
    end
  end

  defp unpark(conn, id) do
    if Map.has_key?(conn.req_cookies, @parked_cookie <> id) do
      delete_resp_cookie(conn, @parked_cookie <> id,
        path: @parked_path,
        secure: conn.scheme == :https
      )
    else
      conn
    end
  end

  defp parked_accounts(conn) do
    for {@parked_cookie <> id, _token} <- conn.req_cookies, do: id
  end

  defp clear_auth_cookies(conn) do
    secure = conn.scheme == :https

    conn
    |> delete_resp_cookie("hs_access", path: "/", secure: secure)
    |> delete_resp_cookie("hs_refresh", path: "/", secure: secure)
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  # --- WebAuthn / Security Keys ---

  alias Hybridsocial.Auth.Webauthn

  def webauthn_register_challenge(conn, _params) do
    identity = conn.assigns.current_identity
    challenge = Webauthn.registration_challenge(identity.id)
    json(conn, challenge)
  end

  def webauthn_register_verify(conn, params) do
    identity = conn.assigns.current_identity

    case Webauthn.verify_registration(identity.id, params) do
      {:ok, cred} ->
        conn
        |> put_status(:created)
        |> json(%{
          id: cred.id,
          name: cred.name,
          credential_id: cred.credential_id,
          created_at: cred.inserted_at
        })

      {:error, :challenge_expired} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "webauthn.challenge_expired"})

      {:error, :invalid_response} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "webauthn.registration_failed"})

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "webauthn.registration_failed", details: format_errors(changeset)})
    end
  end

  def webauthn_auth_challenge(conn, _params) do
    identity = conn.assigns.current_identity
    challenge = Webauthn.authentication_challenge(identity.id)
    json(conn, challenge)
  end

  def webauthn_auth_verify(conn, params) do
    identity = conn.assigns.current_identity

    case Webauthn.verify_authentication(identity.id, params) do
      {:ok, _cred} ->
        json(conn, %{status: "ok", verified: true})

      {:error, :challenge_expired} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "webauthn.challenge_expired"})

      {:error, :credential_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "webauthn.credential_not_found"})

      {:error, _} ->
        conn |> put_status(:unauthorized) |> json(%{error: "webauthn.verification_failed"})
    end
  end

  def webauthn_list(conn, _params) do
    identity = conn.assigns.current_identity
    creds = Webauthn.list_credentials(identity.id)

    json(
      conn,
      Enum.map(creds, fn c ->
        %{
          id: c.id,
          name: c.name,
          credential_id: c.credential_id,
          sign_count: c.sign_count,
          last_used_at: c.last_used_at,
          created_at: c.inserted_at
        }
      end)
    )
  end

  def webauthn_delete(conn, %{"id" => id}) do
    identity = conn.assigns.current_identity

    case Webauthn.delete_credential(id, identity.id) do
      {:ok, _} ->
        json(conn, %{status: "ok"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "webauthn.not_found"})
    end
  end

  # --- Passwordless Login with Security Key (public, no auth) ---

  def webauthn_login_challenge(conn, %{"email" => email}) when is_binary(email) do
    user = Accounts.get_user_by_login(email)

    if user && Webauthn.has_credentials?(user.identity_id) do
      json(conn, Webauthn.authentication_challenge(user.identity_id))
    else
      json(conn, Webauthn.decoy_challenge(email))
    end
  end

  def webauthn_login_challenge(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "email_required"})
  end

  def webauthn_login_verify(conn, %{"email" => email} = params) do
    case Accounts.get_user_by_login(email) do
      nil ->
        conn |> put_status(:unauthorized) |> json(%{error: "auth.invalid_credentials"})

      user ->
        identity_id = user.identity_id

        with {:ok, _cred} <- Webauthn.verify_authentication(identity_id, params),
             :ok <- Accounts.check_may_sign_in(user) do
          # Issue tokens — same as normal login
          ip = to_string(:inet_parse.ntoa(conn.remote_ip))
          ua = Plug.Conn.get_req_header(conn, "user-agent") |> List.first() || ""
          session_info = %{ip_address: ip, user_agent: ua}

          # Preload user with identity for token issuing
          user_with_identity = Hybridsocial.Repo.preload(user, :identity)

          case Hybridsocial.Auth.issue_tokens(user_with_identity, session_info) do
            {:ok, tokens} ->
              # Update last login
              user
              |> Ecto.Changeset.change(
                last_login_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
              )
              |> Hybridsocial.Repo.update()

              conn
              |> set_auth_cookies(tokens)
              |> put_status(:ok)
              |> json(%{
                access_token: tokens.access_token,
                refresh_token: tokens.refresh_token,
                expires_in: tokens.expires_in,
                token_type: "Bearer",
                identity_id: identity_id
              })

            {:error, _} ->
              conn |> put_status(:internal_server_error) |> json(%{error: "auth.token_failed"})
          end
        else
          {:error, :email_not_confirmed, ident_id} ->
            conn
            |> put_status(:forbidden)
            |> json(%{error: "auth.email_not_confirmed", identity_id: ident_id})

          # An expired challenge too: saying so would tell that the account exists.
          {:error, _} ->
            conn |> put_status(:unauthorized) |> json(%{error: "auth.invalid_credentials"})
        end
    end
  end

  def webauthn_login_verify(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "email_required"})
  end
end
