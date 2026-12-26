defmodule HybridsocialWeb.Api.V1.Admin.RulesTest do
  use HybridsocialWeb.ConnCase, async: false

  setup %{conn: conn} do
    Ecto.Adapters.SQL.Sandbox.mode(Hybridsocial.Repo, {:shared, self()})
    start_supervised!(Hybridsocial.Config.Store)
    admin = create_user("rules_admin", "rules_admin@test.com") |> make_admin()
    %{admin: admin_conn(conn, admin), anon: conn}
  end

  test "visitors get the text, hint and translations an admin saved", %{admin: admin, anon: anon} do
    Hybridsocial.Config.set("instance_rules", ["Seeded rule"])

    rule = %{"text" => "Be kind", "hint" => "Always"}
    assert %{"id" => 1} = admin |> post("/api/v1/admin/rules", rule) |> json_response(200)

    ar = %{"ar" => %{"text" => "كن لطيفا", "hint" => ""}}

    assert %{"text" => "Be kind", "translations" => ^ar} =
             admin
             |> put("/api/v1/admin/rules/1", %{"translations" => ar})
             |> json_response(200)

    expected = [
      %{"id" => "1", "text" => "Seeded rule", "hint" => "", "translations" => %{}},
      %{"id" => "2", "text" => "Be kind", "hint" => "Always", "translations" => ar}
    ]

    for path <- ["/api/v1/instance", "/api/v2/instance"] do
      assert %{"rules" => ^expected} = anon |> get(path) |> json_response(200)
    end

    assert [%{"id" => 0, "text" => "Seeded rule"}, %{"id" => 1}] =
             admin |> get("/api/v1/admin/rules") |> json_response(200)
  end

  test "refuses region codes, a second English and blank text", %{admin: admin} do
    text = %{"text" => "x", "hint" => ""}

    for params <- [
          %{"text" => " "},
          %{"text" => "x", "translations" => %{"ar_EG" => text}},
          %{"text" => "x", "translations" => %{"en" => text}},
          %{"text" => "x", "translations" => %{"ar" => %{"text" => "", "hint" => ""}}},
          %{"text" => "x", "translations" => %{"ar" => "x"}}
        ] do
      assert %{"error" => "rule.invalid"} =
               admin |> post("/api/v1/admin/rules", params) |> json_response(422)
    end
  end
end
