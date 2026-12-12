defmodule HybridsocialWeb.Federation.PostObjectControllerTest do
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.Social.Posts

  setup do
    author = create_user("objauthor")

    {:ok, post} =
      Posts.create_post(author.id, %{"content" => "hello fediverse", "visibility" => "public"})

    %{post: post}
  end

  test "serves the Note to an ActivityPub client", %{conn: conn, post: post} do
    conn =
      conn |> put_req_header("accept", "application/activity+json") |> get("/posts/#{post.id}")

    assert %{"type" => "Note", "id" => id} = json_response(conn, 200)
    assert id == post.ap_id
  end

  test "honours the ld+json profile Accept", %{conn: conn, post: post} do
    accept = ~s(application/ld+json; profile="https://www.w3.org/ns/activitystreams")
    conn = conn |> put_req_header("accept", accept) |> get("/posts/#{post.id}")
    assert %{"type" => "Note"} = json_response(conn, 200)
  end

  # A person opening the object id gets the human page, not a 406.
  test "redirects a browser to the post page", %{conn: conn, post: post} do
    conn =
      conn
      |> put_req_header(
        "accept",
        "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
      )
      |> get("/posts/#{post.id}")

    assert redirected_to(conn) == "/post/#{post.id}"
  end

  test "serves an imported post at its old /objects/ id", %{conn: conn, post: post} do
    ap_id = HybridsocialWeb.Endpoint.url() <> "/objects/" <> Ecto.UUID.generate()
    Hybridsocial.Repo.update!(Ecto.Changeset.change(post, ap_id: ap_id))
    path = URI.parse(ap_id).path

    ap = conn |> put_req_header("accept", "application/activity+json") |> get(path)
    assert %{"type" => "Note", "id" => ^ap_id} = json_response(ap, 200)

    html = conn |> put_req_header("accept", "text/html") |> get(path)
    assert redirected_to(html) == "/post/#{post.id}"
  end

  test "404s an unknown /objects/ id, and serves the instance actor's outbox", %{conn: conn} do
    assert conn |> get("/objects/nope") |> json_response(404)
    assert %{"totalItems" => 0} = conn |> get("/actor/outbox") |> json_response(200)
  end
end
