defmodule HybridsocialWeb.Api.V1.SignInRulesTest do
  use HybridsocialWeb.ConnCase, async: false

  alias Hybridsocial.{Accounts, Auth, Repo}
  alias Hybridsocial.Auth.OAuthToken

  setup %{conn: conn} do
    user = create_user("rules", "rules@test.com")
    {:ok, user: user, conn: conn}
  end

  defp account(user), do: Repo.get_by!(Accounts.User, identity_id: user.id)

  defp change(user, attrs),
    do: user |> account() |> Ecto.Changeset.change(attrs) |> Repo.update!()

  test "an account waiting for approval can't sign in", %{user: user, conn: conn} do
    change(user, approval_required: true, approved_at: nil)
    params = %{"email" => "rules@test.com", "password" => valid_password()}

    assert conn |> post("/api/v1/auth/login", params) |> json_response(403) ==
             %{"error" => "auth.awaiting_approval"}

    {:ok, _} = Accounts.approve_account(user.id)
    assert conn |> post("/api/v1/auth/login", params) |> json_response(200)
  end

  test "signing out works with only the refresh cookie", %{conn: conn} do
    {:ok, tokens} = Auth.login("rules@test.com", valid_password())

    assert conn
           |> put_req_cookie("hs_refresh", tokens.refresh_token)
           |> post("/api/v1/auth/logout")
           |> json_response(200)

    assert {:error, :invalid_refresh_token} = Auth.refresh(tokens.refresh_token)
  end

  test "revoking every session takes effect at once", %{user: user, conn: conn} do
    {:ok, tokens} = Auth.login("rules@test.com", valid_password())
    conn = put_req_header(conn, "authorization", "Bearer #{tokens.access_token}")

    assert conn |> get("/api/v1/auth/me") |> json_response(200)
    Accounts.admin_revoke_all_tokens(user.id)
    assert conn |> get("/api/v1/auth/me") |> json_response(401)
  end

  test "a 2FA code works once, and setup can't replace a working secret", %{user: user} do
    {:ok, %{secret: secret}} = Accounts.setup_2fa(user.id)
    code = secret |> Base.decode32!(padding: false) |> NimbleTOTP.verification_code()
    {:ok, _} = Accounts.enable_2fa(user.id, code)

    assert {:ok, _} = Accounts.verify_2fa(user.id, code)
    assert {:error, :invalid_code} = Accounts.verify_2fa(user.id, code)
    assert {:error, :already_enabled} = Accounts.setup_2fa(user.id)
  end

  test "recovery moves sign-in to the new address", %{user: user} do
    {:ok, _code, _} =
      Accounts.complete_recovery(user.id, "New@test.com", valid_password(), valid_password())

    assert Accounts.get_user_by_email("new@test.com")
    refute Accounts.get_user_by_email("rules@test.com")
  end

  test "a confirmation link runs out after a week", %{user: user} do
    hash = Accounts.User.hash_token("link")
    sent = DateTime.add(DateTime.utc_now(), -8, :day)
    change(user, confirmed_at: nil, confirmation_token: hash, confirmation_sent_at: sent)
    assert {:error, :invalid_token} = Accounts.confirm_user("link")

    change(user, confirmation_sent_at: DateTime.utc_now())
    assert {:ok, _} = Accounts.confirm_user("link")
  end

  test "an invite's last use can't be taken twice", %{user: user} do
    {:ok, invite} = Accounts.create_invite(%{"max_uses" => 1, "created_by" => user.id})
    assert {:ok, %{uses: 1}} = Accounts.use_invite(invite.code)
    assert {:error, :invite_max_uses_reached} = Accounts.use_invite(invite.code)
  end

  test "an app's token can't reach account control, whatever its scopes", ctx do
    {:ok, tokens} = Auth.login("rules@test.com", valid_password())
    {:ok, app, _} = Auth.OAuth.create_application(%{"name" => "App", "scopes" => "read write"})

    Repo.get_by!(OAuthToken, token_hash: Auth.Token.hash_token(tokens.access_token))
    |> Ecto.Changeset.change(application_id: app.id, scopes: ["read", "write"])
    |> Repo.update!()

    conn = put_req_header(ctx.conn, "authorization", "Bearer #{tokens.access_token}")
    assert conn |> get("/api/v1/auth/me") |> json_response(200)

    for {method, path} <- [
          {:post, "/api/v1/apps/with_token"},
          {:post, "/api/v1/auth/2fa/setup"},
          {:get, "/api/v1/auth/sessions"},
          {:post, "/api/v1/accounts//migrate"},
          {:delete, "/api/v1/apps/#{app.id}"},
          {:get, "/api/v1/export"}
        ] do
      conn = dispatch(conn, HybridsocialWeb.Endpoint, method, path, %{})
      assert json_response(conn, 403)["error"] == "oauth.not_for_apps"
    end
  end

  test "asking only for unknown scopes grants nothing" do
    app = %{scopes: ["read", "write"]}
    assert Auth.OAuth.grantable_scopes(app, "read nonsense") == ["read"]
    assert Auth.OAuth.grantable_scopes(app, "nonsense") == []
    assert Auth.OAuth.grantable_scopes(app, nil) == ["read", "write"]
  end

  test "a promotion waits for payment", %{user: user} do
    {:ok, promotion} = Hybridsocial.Promotions.create_promotion(user.id)
    assert promotion.status == "pending"
  end

  test "changing the emoji catalogue needs the permission", %{conn: conn} do
    owner = create_admin("catowner")
    mod = create_user("catmod")
    {:ok, _} = Auth.RBAC.assign_role(mod.id, "moderator", owner.id)
    enable_otp(mod)
    allowed? = Auth.RBAC.has_permission?(mod.id, "users.edit")

    conn = conn |> admin_conn(mod) |> post("/api/v1/admin/custom_badges", %{})
    assert conn.status == if(allowed?, do: 422, else: 403)
  end

  test "an account keeps the language it signed up in", %{conn: conn} do
    post(conn, "/api/v1/auth/register", %{
      "handle" => "arabic",
      "email" => "arabic@test.com",
      "password" => valid_password(),
      "password_confirmation" => valid_password(),
      "locale" => "ar"
    })
    |> json_response(201)

    assert Accounts.get_user_by_email("arabic@test.com").locale == "ar"
  end

  describe "who has an account stays private" do
    test "signing up with a taken address looks like a new account", %{conn: conn} do
      sign_up = fn handle, email ->
        post(conn, "/api/v1/auth/register", %{
          "handle" => handle,
          "email" => email,
          "password" => valid_password(),
          "password_confirmation" => valid_password()
        })
      end

      fresh = sign_up.("fresh1", "fresh@test.com") |> json_response(201)
      assert_received {:email, %{subject: confirm}}
      taken = sign_up.("fresh2", "Rules@test.com") |> json_response(201)
      assert_received {:email, %{subject: notice, to: [{_, "rules@test.com"}]} = email}

      assert Map.keys(fresh) == Map.keys(taken)
      assert taken["handle"] == "fresh2"
      refute notice == confirm
      refute email.text_body =~ "confirm?token"
      assert Accounts.get_identity_by_handle("fresh2") == nil
    end

    test "passkey sign-in answers the same for any address", %{conn: conn} do
      ask = fn email ->
        conn
        |> post("/api/v1/auth/webauthn/login/challenge", %{"email" => email})
        |> json_response(200)
        |> Map.fetch!("allowCredentials")
      end

      verify = fn email ->
        conn
        |> post("/api/v1/auth/webauthn/login/verify", %{"email" => email})
        |> json_response(401)
      end

      assert [%{"type" => "public-key"}] = ask.("rules@test.com")
      assert ask.("nobody@test.com") == ask.("nobody@test.com")
      assert ask.("nobody@test.com") != ask.("rules@test.com")
      assert verify.("nobody@test.com") == verify.("rules@test.com")
    end

    test "a suspension shows only with the right password", %{user: user} do
      user |> Ecto.Changeset.change(is_suspended: true) |> Repo.update!()

      assert {:error, :invalid_credentials} =
               Accounts.authenticate_user("rules@test.com", "wrong")

      assert {:error, :account_suspended} =
               Accounts.authenticate_user("rules@test.com", valid_password())
    end
  end
end
