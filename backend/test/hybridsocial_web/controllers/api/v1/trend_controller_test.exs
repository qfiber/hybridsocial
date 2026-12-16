defmodule HybridsocialWeb.Api.V1.TrendControllerTest do
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.Search.TrendingData
  alias Hybridsocial.Repo

  describe "GET /api/v1/trends/tags" do
    test "returns trending hashtags", %{conn: conn} do
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      %TrendingData{}
      |> TrendingData.changeset(%{
        type: "hashtag",
        target_id: "elixir",
        score: 10.5,
        computed_at: now,
        metadata: %{post_count: 5, unique_accounts: 3}
      })
      |> Repo.insert!()

      conn = get(conn, "/api/v1/trends/tags")
      response = json_response(conn, 200)

      assert is_list(response)
      assert length(response) >= 1
      assert hd(response)["name"] == "elixir"
      assert hd(response)["score"] == 10.5
    end

    test "returns empty list when no trending data", %{conn: conn} do
      conn = get(conn, "/api/v1/trends/tags")
      assert json_response(conn, 200) == []
    end
  end

  describe "GET /api/v1/trends/statuses" do
    test "returns empty list when no trending posts", %{conn: conn} do
      conn = get(conn, "/api/v1/trends/statuses")
      assert json_response(conn, 200) == []
    end

    test "returns trending posts with data", %{conn: conn} do
      user = create_user("trendpost", "trendpost@test.com")

      {:ok, post} =
        Hybridsocial.Social.Posts.create_post(user.id, %{
          "content" => "Trending!"
        })

      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      %TrendingData{}
      |> TrendingData.changeset(%{
        type: "post",
        target_id: post.id,
        score: 25.0,
        computed_at: now,
        metadata: %{engagement: 10, unique_accounts: 5}
      })
      |> Repo.insert!()

      conn = get(conn, "/api/v1/trends/statuses")
      response = json_response(conn, 200)

      assert length(response) >= 1
      assert hd(response)["id"] == post.id
      assert hd(response)["score"] == 25.0
    end
  end

  describe "GET /api/v1/trends/links" do
    defp share(handle, url, attrs \\ %{}) do
      user = create_user(handle, "#{handle}@test.com")
      attrs = Map.put(attrs, "content", "Read (this) #{url} <b>now</b>")
      {:ok, _} = Hybridsocial.Social.Posts.create_post(user.id, attrs)
      user
    end

    defp preview(url) do
      Hybridsocial.Repo.insert!(%Hybridsocial.Content.LinkPreview{
        url_hash: :crypto.hash(:sha256, String.downcase(url)) |> Base.encode16(case: :lower),
        url: url,
        title: "Some news",
        fetched_at: DateTime.utc_now()
      })
    end

    test "lists what several people shared in public posts", %{conn: conn} do
      # Longer than the column that names the trending thing.
      shared = "https://news.example/" <> String.duplicate("a", 300)
      once = "https://news.example/once"
      private = "https://news.example/private"
      locked = "https://news.example/locked"
      for url <- [shared, once, private, locked], do: preview(url)

      for h <- ~w(linka linkb), do: share(h, shared)
      for h <- ~w(linkc linkd), do: share(h, private, %{"visibility" => "followers"})
      for h <- ~w(linke linkf), do: share(h, "https://news.example/no-preview")
      for h <- ~w(linki linkj), do: share(h, HybridsocialWeb.Endpoint.url() <> "/post/1")
      share("linkg", once)

      for h <- ~w(linkh linkk) do
        share(h, locked) |> Ecto.Changeset.change(is_locked: true) |> Hybridsocial.Repo.update!()
      end

      # The second run replaces the first.
      for _ <- 1..2, do: :ok = Hybridsocial.Trending.compute_trending_links()

      assert [%{"url" => ^shared, "title" => "Some news", "history" => [day]}] =
               conn |> get("/api/v1/trends/links") |> json_response(200)

      assert %{"accounts" => "2", "uses" => "2"} = day
    end
  end
end
