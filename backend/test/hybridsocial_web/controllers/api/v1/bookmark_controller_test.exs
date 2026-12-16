defmodule HybridsocialWeb.Api.V1.BookmarkControllerTest do
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.Social.Posts

  defp login(conn, email) do
    {:ok, tokens} = Hybridsocial.Auth.login(email, "password1234567890")
    put_req_header(conn, "authorization", "Bearer #{tokens.access_token}")
  end

  defp setup_user(%{conn: conn}) do
    identity = create_user("bmtestuser", "bmtestuser@test.com")
    conn = login(conn, "bmtestuser@test.com")
    %{conn: conn, identity: identity}
  end

  describe "POST /api/v1/statuses/:id/bookmark" do
    setup :setup_user

    test "bookmarks a post", %{conn: conn, identity: identity} do
      {:ok, post_record} = Posts.create_post(identity.id, %{"content" => "Bookmark me"})

      conn = post(conn, "/api/v1/statuses/#{post_record.id}/bookmark")
      response = json_response(conn, 200)
      assert response["post_id"] == post_record.id
    end

    test "returns error for duplicate bookmark", %{conn: conn, identity: identity} do
      {:ok, post_record} = Posts.create_post(identity.id, %{"content" => "Bookmark me twice"})

      post(conn, "/api/v1/statuses/#{post_record.id}/bookmark")
      conn = post(conn, "/api/v1/statuses/#{post_record.id}/bookmark")
      assert json_response(conn, 422)["error"] == "validation.failed"
    end
  end

  describe "posts the viewer can't read" do
    setup :setup_user

    setup do
      author = create_user("bmauthor")

      {:ok, secret} =
        Posts.create_post(author.id, %{"content" => "secret", "visibility" => "followers"})

      {:ok, secret: secret}
    end

    test "can't be bookmarked or favourited", %{conn: conn, secret: secret} do
      for action <- ["bookmark", "favourite"] do
        assert conn |> post("/api/v1/statuses/#{secret.id}/#{action}") |> json_response(404)
      end

      assert {:error, :not_found} = Posts.react(secret.id, create_user("bmother").id, "like")
    end

    test "are left out of older bookmarks and favourites", ctx do
      %{conn: conn, identity: identity, secret: secret} = ctx

      Hybridsocial.Repo.insert!(%Hybridsocial.Social.Bookmark{
        identity_id: identity.id,
        post_id: secret.id
      })

      {:ok, _} = Posts.react(secret.id, identity.id, "like", remote: true)

      assert json_response(get(conn, "/api/v1/bookmarks"), 200)["data"] == []
      assert Posts.reacted_posts(identity.id) == []
    end
  end

  describe "DELETE /api/v1/statuses/:id/bookmark" do
    setup :setup_user

    test "removes a bookmark", %{conn: conn, identity: identity} do
      {:ok, post_record} = Posts.create_post(identity.id, %{"content" => "Unbookmark me"})

      post(conn, "/api/v1/statuses/#{post_record.id}/bookmark")
      conn = delete(conn, "/api/v1/statuses/#{post_record.id}/bookmark")
      assert json_response(conn, 200)["message"] == "bookmark.removed"
    end

    test "returns error when bookmark does not exist", %{conn: conn, identity: identity} do
      {:ok, post_record} = Posts.create_post(identity.id, %{"content" => "Not bookmarked"})

      conn = delete(conn, "/api/v1/statuses/#{post_record.id}/bookmark")
      assert json_response(conn, 404)["error"] == "bookmark.not_found"
    end
  end

  describe "GET /api/v1/bookmarks" do
    setup :setup_user

    test "lists bookmarked posts", %{conn: conn, identity: identity} do
      {:ok, post_record} = Posts.create_post(identity.id, %{"content" => "Bookmarked post"})
      post(conn, "/api/v1/statuses/#{post_record.id}/bookmark")

      conn = get(conn, "/api/v1/bookmarks")
      response = json_response(conn, 200)
      assert is_list(response["data"])
      assert length(response["data"]) == 1
      assert hd(response["data"])["content"] == "Bookmarked post"
    end

    test "returns empty list when no bookmarks", %{conn: conn} do
      conn = get(conn, "/api/v1/bookmarks")
      response = json_response(conn, 200)
      assert response["data"] == []
    end
  end
end
