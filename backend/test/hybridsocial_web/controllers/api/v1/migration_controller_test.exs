defmodule HybridsocialWeb.Api.V1.MigrationControllerTest do
  use HybridsocialWeb.ConnCase

  describe "POST /api/v1/accounts/also_known_as" do
    setup %{conn: conn} do
      user = create_user("akauser", "akauser@test.com")
      %{conn: auth_conn(conn, user), user: user}
    end

    test "adds an alsoKnownAs URI", %{conn: conn} do
      conn =
        post(conn, "/api/v1/accounts/also_known_as", %{
          "uri" => "https://other.server/actors/123"
        })

      assert %{"also_known_as" => aka} = json_response(conn, 200)
      assert "https://other.server/actors/123" in aka
    end

    test "returns error when uri is missing", %{conn: conn} do
      conn = post(conn, "/api/v1/accounts/also_known_as", %{})
      assert %{"error" => "also_known_as.uri_required"} = json_response(conn, 400)
    end
  end

  describe "POST /api/v1/accounts/migrate" do
    setup %{conn: conn} do
      user = create_user("miguser", "miguser@test.com")
      %{conn: auth_conn(conn, user), user: user}
    end

    test "returns error when target_account is missing", %{conn: conn} do
      conn = post(conn, "/api/v1/accounts/migrate", %{})
      assert %{"error" => "migration.target_required"} = json_response(conn, 400)
    end

    test "returns error for invalid target URL", %{conn: conn} do
      conn =
        post(conn, "/api/v1/accounts/migrate", %{
          "target_account" => "not-a-valid-url",
          "password" => valid_password()
        })

      assert %{"error" => _} = json_response(conn, 422)
    end
  end

  test "moving or deleting the account asks for the password", %{conn: conn} do
    user = create_user("migpass", "migpass@test.com")
    conn = auth_conn(conn, user)

    for params <- [%{}, %{"password" => "not my password"}] do
      move = Map.put(params, "target_account", "https://example.com/users/me")
      assert conn |> post("/api/v1/accounts/migrate", move) |> json_response(403)
      assert conn |> delete("/api/v1/accounts/delete", params) |> json_response(403)
    end

    refute Hybridsocial.Repo.reload!(user).deleted_at

    assert conn
           |> delete("/api/v1/accounts/delete", %{"password" => valid_password()})
           |> json_response(200)
  end

  describe "unauthenticated access" do
    test "returns 401 for unauthenticated migrate request", %{conn: conn} do
      conn = post(conn, "/api/v1/accounts/migrate", %{"target_account" => "https://example.com"})
      assert json_response(conn, 401)["error"] == "auth.unauthorized"
    end

    test "returns 401 for unauthenticated also_known_as request", %{conn: conn} do
      conn = post(conn, "/api/v1/accounts/also_known_as", %{"uri" => "https://example.com"})
      assert json_response(conn, 401)["error"] == "auth.unauthorized"
    end
  end
end
