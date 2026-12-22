defmodule HybridsocialWeb.Api.V1.OtpAttemptsTest do
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.Accounts

  setup %{conn: conn} do
    admin = create_admin("otp_admin")
    secret = NimbleTOTP.secret()

    admin.id
    |> Accounts.get_user_by_identity()
    |> Ecto.Changeset.change(otp_secret: Base.encode32(secret, padding: false))
    |> Hybridsocial.Repo.update!()

    %{conn: auth_conn(conn, admin), code: NimbleTOTP.verification_code(secret)}
  end

  defp unlock(conn, code) do
    post(conn, "/api/v1/admin/sudo", %{"password" => "password1234567890", "code" => code})
  end

  test "wrong codes count together, wherever a code is asked for", %{conn: conn, code: code} do
    for _ <- 1..4, do: assert(json_response(unlock(conn, "000000"), 401))

    for _ <- 1..3 do
      assert conn |> delete("/api/v1/auth/2fa", %{"code" => "000000"}) |> json_response(422)
      assert conn |> post("/api/v1/auth/2fa/verify", %{"code" => "000000"}) |> json_response(422)
    end

    assert json_response(unlock(conn, code), 429)["error"] == "rate_limit.exceeded"
    assert conn |> delete("/api/v1/auth/2fa", %{"code" => code}) |> json_response(429)
    assert conn |> post("/api/v1/auth/2fa/verify", %{"code" => code}) |> json_response(429)
  end

  test "a right code unlocks the admin panel and clears the count", %{conn: conn, code: code} do
    for _ <- 1..9, do: unlock(conn, "000000")
    assert json_response(unlock(conn, code), 200)
    assert json_response(unlock(conn, "000000"), 401)
  end
end
