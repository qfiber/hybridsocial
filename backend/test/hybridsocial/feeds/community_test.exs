defmodule Hybridsocial.Feeds.CommunityTest do
  use Hybridsocial.DataCase, async: true

  import Ecto.Query

  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Feeds.Community
  alias Hybridsocial.Repo
  alias Hybridsocial.Social
  alias Hybridsocial.Social.{Boost, Post, Posts}

  # A bare identity: these tests never log in, and hashing passwords is slow.
  defp user(handle, attrs \\ %{}) do
    id = Ecto.UUID.generate()

    %Identity{
      id: id,
      type: "user",
      handle: "#{handle}#{System.unique_integer([:positive])}",
      display_name: handle,
      ap_actor_url: "https://local.test/actors/#{id}",
      inbox_url: "https://local.test/actors/#{id}/inbox",
      outbox_url: "https://local.test/actors/#{id}/outbox",
      public_key: "test",
      private_key: "test"
    }
    |> Map.merge(attrs)
    |> Repo.insert!()
  end

  defp remote(handle),
    do: user(handle, %{is_local: false, ap_actor_url: "https://remote.example/users/#{handle}"})

  defp post(author, content \\ "hello") do
    {:ok, post} = Posts.create_post(author.id, %{"content" => content})
    post
  end

  # `at` is minutes after noon yesterday, so a test's boosts share a UTC day.
  defp boost(post, booster, at \\ 0) do
    noon = DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.to_date()
    at = noon |> DateTime.new!(~T[12:00:00.000000]) |> DateTime.add(at, :minute)
    Repo.insert!(%Boost{post_id: post.id, identity_id: booster.id, inserted_at: at})
    post
  end

  defp set_fields(schema, id, fields),
    do: from(r in schema, where: r.id == ^id) |> Repo.update_all(set: fields)

  defp ids(opts \\ []), do: opts |> Community.list() |> Enum.map(&elem(&1, 0).id)

  test "a post several members boosted appears once, at its newest boost, naming them" do
    author = remote("author")
    shared = author |> post() |> boost(user("ann"), 0) |> boost(user("bob"), 9)
    other = author |> post() |> boost(user("cat"), 5)

    assert [{first, %{names: ["bob", "ann"], count: 2}}, {second, %{names: ["cat"]}}] =
             Community.list()

    assert {first.id, second.id} == {shared.id, other.id}
  end

  test "only boosts by visible local members count" do
    author = user("author")
    author |> post() |> boost(remote("far"))
    author |> post() |> boost(author)
    author |> post() |> boost(user("locked", %{is_locked: true}))
    author |> post() |> boost(user("gone", %{is_suspended: true}))
    author |> post() |> boost(user("quiet", %{is_shadow_banned: true}))

    assert ids() == []
  end

  test "one member fills only their daily share, and later boosts don't displace it" do
    booster = user("busy")
    posts = for n <- 1..5, do: "a#{n}" |> user() |> post() |> boost(booster, n)

    assert ids() == posts |> Enum.take(3) |> Enum.reverse() |> Enum.map(& &1.id)
  end

  test "leaves out posts that are private, hidden, deleted or by a moderated author" do
    booster = fn -> user("booster") end
    now = DateTime.utc_now()

    for fields <- [[visibility: "followers"], [hidden_at: now], [deleted_at: now]] do
      post = "author" |> user() |> post() |> boost(booster.())
      set_fields(Post, post.id, fields)
    end

    silenced = user("silenced")
    silenced |> post() |> boost(booster.())
    set_fields(Identity, silenced.id, is_silenced: true)

    assert ids() == []
  end

  test "applies the viewer's blocks and mutes to the author and to the booster" do
    viewer = user("viewer")
    [author, blocked, muted, boosts_muted] = for h <- ~w(a b c d), do: user(h)
    by_author = author |> post() |> boost(user("x"))
    post() |> boost(blocked)
    post() |> boost(muted)
    both = post() |> boost(boosts_muted, 1) |> boost(user("ok"), 2)

    {:ok, _} = Social.block(viewer.id, author.id)
    {:ok, _} = Social.block(viewer.id, blocked.id)
    {:ok, _} = Social.mute(viewer.id, muted.id)
    :ok = Social.mute_boosts(viewer.id, boosts_muted.id)

    assert by_author.id in ids()
    assert [{post, %{names: ["ok"], count: 1}}] = Community.list(viewer_id: viewer.id)
    assert post.id == both.id
  end

  test "pages by the last post's id without repeats or gaps, ties included" do
    posts = for n <- 1..7, do: post() |> boost(user("b#{n}"), div(n, 3))

    page1 = ids(limit: 3)
    page2 = ids(limit: 3, max_id: List.last(page1))
    page3 = ids(limit: 3, max_id: List.last(page2))

    assert Enum.sort(page1 ++ page2 ++ page3) == posts |> Enum.map(& &1.id) |> Enum.sort()
    assert ids(max_id: List.last(page3)) == []
    assert ids(max_id: Ecto.UUID.generate()) == []
    assert ids(max_id: "nonsense") == []
  end

  test "drops boosts older than the window" do
    post() |> boost(user("old"), -60 * 24 * 40)
    assert ids() == []
  end

  test "an anonymous viewer gets no sensitive posts, and only local ones on request" do
    sensitive = post() |> boost(user("a"))
    set_fields(Post, sensitive.id, sensitive: true)
    far = "far" |> remote() |> post() |> boost(user("b"))
    near = post() |> boost(user("c"), 1)

    assert ids() == [near.id, far.id]
    assert ids(local_only: true) == [near.id]
    assert sensitive.id in ids(viewer_id: user("viewer").id)
  end

  defp post, do: post(user("author"))
end
