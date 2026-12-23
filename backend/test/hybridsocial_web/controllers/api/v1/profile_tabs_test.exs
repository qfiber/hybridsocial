defmodule HybridsocialWeb.Api.V1.ProfileTabsTest do
  use HybridsocialWeb.ConnCase, async: true

  import Ecto.Query

  alias Hybridsocial.Repo
  alias Hybridsocial.Social
  alias Hybridsocial.Social.{Boost, Posts}

  defp user(prefix), do: create_user("#{prefix}#{System.unique_integer([:positive])}")

  defp post!(identity, attrs) do
    {:ok, post} = Posts.create_post(identity.id, Map.merge(%{"content" => "x"}, attrs))
    post
  end

  # Boosts made in one test land in the same microsecond often enough to make
  # the order flaky, so each one is moved `n` seconds into the past.
  defp boost!(post, identity, seconds_ago) do
    {:ok, boost} = Posts.boost(post.id, identity.id)
    at = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)
    {1, _} = Repo.update_all(from(b in Boost, where: b.id == ^boost.id), set: [inserted_at: at])
    boost
  end

  defp ids(entries), do: Enum.map(entries, & &1["id"])

  setup %{conn: conn} do
    owner = user("pt_owner")
    author = user("pt_author")
    %{owner: owner, author: author, viewer: auth_conn(conn, user("pt_viewer"))}
  end

  describe "only_replies" do
    test "lists the account's replies and nothing else", ctx do
      %{viewer: viewer, owner: owner, author: author} = ctx
      root = post!(author, %{"content" => "root"})
      own = post!(owner, %{"content" => "own"})
      reply = post!(owner, %{"content" => "reply", "parent_id" => root.id})

      body =
        viewer
        |> get("/api/v1/accounts/#{owner.id}/statuses", %{"only_replies" => "true"})
        |> json_response(200)

      assert ids(body) == [reply.id]
      refute own.id in ids(body)
    end
  end

  describe "only_boosts" do
    test "lists what the account boosted, newest boost first, as boost entries", ctx do
      %{viewer: viewer, owner: owner, author: author} = ctx
      older = post!(author, %{"content" => "older"})
      newer = post!(author, %{"content" => "newer"})
      _own = post!(owner, %{"content" => "own"})
      b1 = boost!(older, owner, 20)
      b2 = boost!(newer, owner, 10)

      body =
        viewer
        |> get("/api/v1/accounts/#{owner.id}/statuses", %{"only_boosts" => "true"})
        |> json_response(200)

      assert ids(body) == [b2.id, b1.id]
      assert Enum.all?(body, &(&1["type"] == "boost"))
      assert Enum.map(body, & &1["post"]["id"]) == [newer.id, older.id]
      assert hd(body)["account"]["id"] == owner.id
    end

    test "pages by the boost id or by the boosted post's id", ctx do
      %{viewer: viewer, owner: owner, author: author} = ctx

      [b1, b2, b3] =
        for n <- 1..3 do
          boost!(post!(author, %{"content" => "p#{n}"}), owner, 40 - n * 10)
        end

      page = fn cursor ->
        viewer
        |> get("/api/v1/accounts/#{owner.id}/statuses", %{
          "only_boosts" => "true",
          "limit" => "1",
          "max_id" => cursor
        })
        |> json_response(200)
        |> ids()
      end

      assert page.(b3.id) == [b2.id]
      assert page.(b2.post_id) == [b1.id]
    end

    test "hides boosts of authors the viewer blocked", ctx do
      %{conn: conn, owner: owner, author: author} = ctx
      other = user("pt_other")
      hidden = post!(author, %{"content" => "from a blocked author"})
      shown = post!(other, %{"content" => "public"})
      boost!(hidden, owner, 20)
      boost!(shown, owner, 10)

      viewer = user("pt_blocker")
      {:ok, _} = Social.block(viewer.id, author.id)

      body =
        conn
        |> auth_conn(viewer)
        |> get("/api/v1/accounts/#{owner.id}/statuses", %{"only_boosts" => "true"})
        |> json_response(200)

      assert Enum.map(body, & &1["post"]["id"]) == [shown.id]
    end

    test "leaves out a locked author's post when nobody is logged in", ctx do
      %{conn: conn, viewer: viewer, owner: owner, author: author} = ctx
      boost = author |> post!(%{}) |> boost!(owner, 5)
      author |> Ecto.Changeset.change(is_locked: true) |> Repo.update!()

      for {conn, expected} <- [{conn, []}, {viewer, [boost.id]}] do
        path = "/api/v1/accounts/#{owner.id}/statuses?only_boosts=true"
        assert conn |> get(path) |> json_response(200) |> ids() == expected
      end
    end
  end

  describe "posts and boosts together" do
    test "page by the id of the last entry", ctx do
      %{viewer: viewer, owner: owner, author: author} = ctx
      at = &DateTime.add(DateTime.utc_now(), -&1, :second)

      own = fn seconds_ago ->
        owner
        |> post!(%{})
        |> Ecto.Changeset.change(published_at: at.(seconds_ago))
        |> Repo.update!()
      end

      entries = [
        own.(10),
        boost!(post!(author, %{}), owner, 20),
        own.(30),
        boost!(post!(author, %{}), owner, 40)
      ]

      page = fn params ->
        viewer
        |> get(
          "/api/v1/accounts/#{owner.id}/statuses",
          Map.merge(%{"include_boosts" => "true", "limit" => "1"}, params)
        )
        |> json_response(200)
        |> ids()
      end

      ids = Enum.map(entries, & &1.id)
      assert page.(%{"limit" => "10"}) == ids

      for [id, next] <- Enum.chunk_every(ids, 2, 1, :discard) do
        assert page.(%{"max_id" => id}) == [next]
      end
    end

    test "are what a Mastodon client gets, unless it excludes reblogs", ctx do
      %{viewer: viewer, owner: owner, author: author} = ctx
      boosted = post!(author, %{})
      boost!(boosted, owner, 5)
      client = put_req_header(viewer, "x-api-compat", "mastodon")
      path = "/api/v1/accounts/#{owner.id}/statuses"

      assert [%{"reblog" => %{"id" => id}}] = client |> get(path) |> json_response(200)
      assert id == boosted.id
      assert client |> get(path, %{"exclude_reblogs" => "true"}) |> json_response(200) == []
    end

    test "the posts tab still leaves boosts out", ctx do
      %{viewer: viewer, owner: owner, author: author} = ctx
      boost!(post!(author, %{"content" => "boosted"}), owner, 5)
      own = post!(owner, %{"content" => "own"})

      body = viewer |> get("/api/v1/accounts/#{owner.id}/statuses") |> json_response(200)
      assert ids(body) == [own.id]
    end
  end
end
