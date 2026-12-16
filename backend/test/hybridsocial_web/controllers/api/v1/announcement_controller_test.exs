defmodule HybridsocialWeb.Api.V1.AnnouncementControllerTest do
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.Admin.Announcement

  test "a dismissal counts for that account only", %{conn: conn} do
    {:ok, a} = Announcement.create(%{"content" => "Maintenance tonight"})
    {:ok, _draft} = Announcement.create(%{"content" => "Draft", "published" => false})
    me = auth_conn(conn, create_user("annme", "annme@test.com"))
    other = auth_conn(conn, create_user("annother", "annother@test.com"))
    path = "/api/v1/announcements"
    ids = fn conn -> for a <- conn |> get(path) |> json_response(200), do: a["id"] end

    assert conn |> post("#{path}/#{a.id}/dismiss") |> json_response(401)
    assert me |> post("#{path}/nope/dismiss") |> json_response(404)
    # Twice is fine: two devices may both send it.
    for _ <- 1..2, do: assert(me |> post("#{path}/#{a.id}/dismiss") |> json_response(200))

    assert ids.(me) == []
    assert ids.(other) == [a.id]
    assert ids.(conn) == [a.id]
  end
end
