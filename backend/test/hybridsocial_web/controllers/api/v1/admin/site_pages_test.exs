defmodule HybridsocialWeb.Api.V1.Admin.SitePagesTest do
  use HybridsocialWeb.ConnCase, async: false

  setup %{conn: conn} do
    Hybridsocial.SitePages.ensure_defaults()
    admin = create_user("pages_admin", "pages_admin@test.com") |> make_admin()
    page = Hybridsocial.SitePages.get_page_by_slug("terms")
    %{admin: admin_conn(conn, admin), anon: conn, path: "/api/v1/admin/site_pages/#{page.id}"}
  end

  test "visitors get a translation, rendered from its Markdown", ctx do
    ar = %{"title" => "الشروط", "body_markdown" => "- بند", "body_html" => "<script>x</script>"}

    ctx.admin |> put(ctx.path, %{"translations" => %{"ar" => ar}}) |> json_response(200)

    assert %{"data" => %{"title" => "Terms of Service", "translations" => %{"ar" => shown}}} =
             ctx.anon |> get("/api/v1/pages/site/terms") |> json_response(200)

    assert %{"title" => "الشروط", "body_html" => html} = shown
    assert html =~ "<li>"
    refute html =~ "script"
    refute Map.has_key?(shown, "body_markdown")

    # Saving only the English text keeps the translation; an empty map removes it.
    assert %{"data" => %{"translations" => %{"ar" => _}}} =
             ctx.admin |> put(ctx.path, %{"title" => "Terms"}) |> json_response(200)

    assert %{"data" => %{"translations" => none}} =
             ctx.admin
             |> put_req_header("content-type", "application/json")
             |> put(ctx.path, Jason.encode!(%{"translations" => %{}}))
             |> json_response(200)

    assert none == %{}
  end

  test "refuses region codes, a second English and incomplete translations", ctx do
    text = %{"title" => "x", "body_markdown" => "x"}

    for translations <- [
          %{"ar_EG" => text},
          %{"en" => text},
          %{"ar" => %{text | "title" => " "}},
          %{"ar" => %{text | "body_markdown" => ""}},
          %{"ar" => %{text | "title" => String.duplicate("x", 101)}},
          %{"ar" => "x"},
          nil
        ] do
      assert %{"error" => "validation.failed"} =
               ctx.admin
               |> put(ctx.path, %{"translations" => translations})
               |> json_response(422)
    end
  end
end
