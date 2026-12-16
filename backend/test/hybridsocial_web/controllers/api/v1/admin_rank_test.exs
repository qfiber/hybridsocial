defmodule HybridsocialWeb.Api.V1.AdminRankTest do
  # Staff can't hand out, take away or act on power they don't have themselves.
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.Auth.RBAC

  setup %{conn: conn} do
    owner = create_admin("rankowner")
    admin = create_user("rankadmin")
    {:ok, _} = RBAC.assign_role(admin.id, "admin", owner.id)
    enable_otp(admin)
    user = create_user("rankuser")

    {:ok,
     owner: owner,
     admin: admin,
     user: user,
     as_owner: admin_conn(conn, owner),
     as_admin: admin_conn(conn, admin)}
  end

  test "an admin can't make anyone owner, or remove the owner", ctx do
    for id <- [ctx.admin.id, ctx.user.id] do
      conn = post(ctx.as_admin, "/api/v1/admin/users/#{id}/assign_role", %{"role" => "owner"})
      assert json_response(conn, 403)["error"] == "permission.denied"
      refute "owner" in RBAC.get_roles(id)
    end

    conn =
      post(ctx.as_admin, "/api/v1/admin/users/#{ctx.owner.id}/remove_role", %{"role" => "owner"})

    assert json_response(conn, 403)
    assert "owner" in RBAC.get_roles(ctx.owner.id)
  end

  test "an admin can't create an owner account", %{as_admin: conn} do
    conn =
      post(conn, "/api/v1/admin/users", %{
        "handle" => "ranknew",
        "email" => "ranknew@test.com",
        "password" => valid_password(),
        "roles" => ["owner", "moderator"]
      })

    assert json_response(conn, 201)["assigned_roles"] == ["moderator"]
  end

  test "an admin can't take over, suspend or delete the owner", %{as_admin: conn, owner: owner} do
    base = "/api/v1/admin/users/#{owner.id}"

    assert conn |> post("#{base}/reset_password") |> json_response(403)
    assert conn |> put("#{base}/email", %{"email" => "mine@test.com"}) |> json_response(403)
    assert conn |> delete("#{base}/otp") |> json_response(403)

    assert conn |> delete(base) |> json_response(403)
    assert conn |> post("#{base}/suspend") |> json_response(403)

    assert conn
           |> post("/api/v1/admin/accounts/#{owner.id}/action", %{"action" => "suspend"})
           |> json_response(403)

    assert Hybridsocial.Accounts.active_identity?(owner.id)
  end

  test "an admin still manages roles at or below their own, and ordinary users", ctx do
    path = "/api/v1/admin/users/#{ctx.user.id}"

    assert ctx.as_admin
           |> post("#{path}/assign_role", %{"role" => "moderator"})
           |> json_response(200)

    assert ctx.as_admin
           |> post("#{path}/remove_role", %{"role" => "moderator"})
           |> json_response(200)

    assert ctx.as_admin |> post("#{path}/reset_password") |> json_response(200)
  end

  test "the owner holds every permission, so nothing is out of the owner's reach", ctx do
    all = Enum.map(RBAC.list_permissions(), & &1.name)
    assert RBAC.check_holds_all(ctx.owner.id, all) == :ok

    conn =
      post(ctx.as_owner, "/api/v1/admin/users/#{ctx.user.id}/assign_role", %{"role" => "owner"})

    assert json_response(conn, 200)
  end

  test "a custom role with roles.manage can't be used to climb", %{conn: conn} = ctx do
    {:ok, role} = RBAC.create_role(%{"name" => "rolekeeper", "description" => "x"})
    by_name = Map.new(RBAC.list_permissions(), &{&1.name, &1.id})

    for name <- ["roles.manage", "roles.view"],
        do: {:ok, _} = RBAC.add_permission_to_role(role.id, by_name[name])

    {:ok, _} = RBAC.assign_role(ctx.user.id, "rolekeeper", ctx.owner.id)
    enable_otp(ctx.user)
    conn = admin_conn(conn, ctx.user)
    {:ok, owner_role} = RBAC.get_role("owner")

    grant = %{"permission_id" => by_name["users.manage"]}
    assert conn |> post("/api/v1/admin/roles/#{role.id}/permissions", grant) |> json_response(403)

    assert conn
           |> post("/api/v1/admin/users/#{ctx.user.id}/roles", %{"role_id" => owner_role.id})
           |> json_response(403)

    [assignment] = RBAC.get_identity_roles(ctx.owner.id)

    assert conn
           |> delete("/api/v1/admin/users/#{ctx.user.id}/roles/#{assignment.id}")
           |> json_response(403)
  end
end
