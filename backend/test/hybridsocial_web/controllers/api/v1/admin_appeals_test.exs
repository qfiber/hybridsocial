defmodule HybridsocialWeb.Api.V1.AdminAppealsTest do
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.Moderation
  alias Hybridsocial.Notifications.Notification
  alias Hybridsocial.Repo
  alias Hybridsocial.Social.Posts

  test "an appeal over a sensitive mark tells staff who, which post and why", %{conn: conn} do
    author = create_user("appeal_author")
    admin = create_admin("appeal_admin")
    conn = admin_conn(conn, admin)
    {:ok, post} = Posts.create_post(author.id, %{"content" => "hm", "visibility" => "public"})

    assert %{"error" => "moderation.reason_required"} =
             conn |> post("/api/v1/admin/posts/#{post.id}/sensitive", %{}) |> json_response(422)

    assert %{"error" => "moderation.reason_required"} =
             conn |> delete("/api/v1/admin/posts/#{post.id}") |> json_response(422)

    assert conn
           |> post("/api/v1/admin/posts/#{post.id}/sensitive", %{"reason" => "nudity"})
           |> json_response(200)

    [td] = Moderation.list_takedowns_for_owner(author.id)
    {:ok, appeal} = Moderation.create_takedown_appeal(author.id, td.id, "it is a statue")

    assert %{"data" => [listed]} = conn |> get("/api/v1/admin/appeals") |> json_response(200)
    assert listed["account"]["handle"] == author.handle

    assert listed["takedown"] == %{
             "target_type" => "post_sensitive",
             "target_id" => post.id,
             "reason" => "nudity"
           }

    assert %{"data" => %{"status" => "approved", "takedown" => %{}}} =
             conn |> post("/api/v1/admin/appeals/#{appeal.id}/approve", %{}) |> json_response(200)

    assert Repo.get_by(Notification, recipient_id: author.id, type: "appeal_approved")
  end

  test "a declined appeal notifies the author", %{conn: conn} do
    author = create_user("declined_author")
    admin = create_admin("declined_admin")
    {:ok, post} = Posts.create_post(author.id, %{"content" => "hm", "visibility" => "public"})
    {:ok, _} = Posts.admin_force_sensitive(post.id, admin.id, "nudity")
    [td] = Moderation.list_takedowns_for_owner(author.id)
    {:ok, appeal} = Moderation.create_takedown_appeal(author.id, td.id, "it is a statue")

    conn
    |> admin_conn(admin)
    |> post("/api/v1/admin/appeals/#{appeal.id}/reject", %{"response" => "It stays."})
    |> json_response(200)

    assert Repo.get_by(Notification, recipient_id: author.id, type: "appeal_rejected")
  end
end
