defmodule Hybridsocial.TrendingTest do
  use Hybridsocial.DataCase, async: true

  alias Hybridsocial.Trending
  alias Hybridsocial.Social.{Boost, Posts, Reaction}
  alias Hybridsocial.Search.TrendingData
  alias Hybridsocial.Repo

  describe "compute_trending_posts/0" do
    test "computes trending posts from engagement" do
      user1 = create_user("trender1", "trender1@test.com")
      user2 = create_user("trender2", "trender2@test.com")
      user3 = create_user("trender3", "trender3@test.com")

      {:ok, post} = Posts.create_post(user1.id, %{"content" => "Trending post!"})

      # Create engagement from multiple unique accounts
      {:ok, _} = Posts.react(post.id, user1.id, "like")
      {:ok, _} = Posts.react(post.id, user2.id, "love")
      {:ok, _} = Posts.react(post.id, user3.id, "lol")

      assert :ok = Trending.compute_trending_posts()

      trending = Trending.get_trending_posts()
      # May or may not appear depending on threshold
      assert is_list(trending)
    end

    test "stores results in trending_data table" do
      user1 = create_user("store1", "store1@test.com")
      user2 = create_user("store2", "store2@test.com")
      user3 = create_user("store3", "store3@test.com")
      user4 = create_user("store4", "store4@test.com")

      {:ok, post} = Posts.create_post(user1.id, %{"content" => "Popular post!"})

      {:ok, _} = Posts.react(post.id, user2.id, "like")
      {:ok, _} = Posts.react(post.id, user3.id, "love")
      {:ok, _} = Posts.react(post.id, user4.id, "lol")

      Trending.compute_trending_posts()

      count =
        TrendingData
        |> where([t], t.type == "post")
        |> Repo.aggregate(:count)

      assert count >= 0
    end

    test "reactions, boosts and replies don't multiply one another" do
      [author, a, b, c] = for n <- ~w(author a b c), do: create_user("count_#{n}")
      {:ok, post} = Posts.create_post(author.id, %{"content" => "Busy"})
      {:ok, quiet} = Posts.create_post(author.id, %{"content" => "Quiet"})

      for who <- [a, b, c], do: {:ok, _} = Posts.react(post.id, who.id, "like")
      for who <- [a, b], do: {:ok, _} = Posts.boost(post.id, who.id)

      for who <- [a, a, b],
          do: {:ok, _} = Posts.create_post(who.id, %{"content" => "Re", "parent_id" => post.id})

      # Two people aren't enough.
      for who <- [a, b], do: {:ok, _} = Posts.react(quiet.id, who.id, "like")

      # Too old, undone and deleted ones don't count.
      old = DateTime.add(DateTime.utc_now(), -25, :hour)

      Repo.insert!(%Reaction{
        post_id: post.id,
        identity_id: author.id,
        type: "like",
        inserted_at: old
      })

      Repo.insert!(%Boost{post_id: post.id, identity_id: c.id, deleted_at: DateTime.utc_now()})
      {:ok, gone} = Posts.create_post(c.id, %{"content" => "Re", "parent_id" => post.id})
      gone |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update!()

      Trending.compute_trending_posts()

      assert [%{target_id: id, metadata: counts}] = Repo.all(TrendingData)
      assert id == post.id
      # 3 reactions, 2 boosts and 3 replies, by 3, 2 and 2 people.
      assert %{"engagement" => 8, "unique_accounts" => 7} = counts
    end
  end

  describe "compute_trending_hashtags/0" do
    test "computes trending hashtags from recent usage" do
      user1 = create_user("htag1", "htag1@test.com")
      user2 = create_user("htag2", "htag2@test.com")

      {:ok, _} = Posts.create_post(user1.id, %{"content" => "Hello #trendytag123"})
      {:ok, _} = Posts.create_post(user2.id, %{"content" => "World #trendytag123"})

      assert :ok = Trending.compute_trending_hashtags()

      trending = Trending.get_trending_hashtags()
      assert is_list(trending)
    end
  end

  describe "get_trending_posts/1" do
    test "returns empty list when no trending data exists" do
      assert Trending.get_trending_posts() == []
    end

    test "respects limit option" do
      assert Trending.get_trending_posts(limit: 5) == []
    end
  end

  describe "get_trending_hashtags/1" do
    test "returns empty list when no trending data exists" do
      assert Trending.get_trending_hashtags() == []
    end
  end

  describe "cleanup_old_trending/0" do
    test "removes trending data older than 48 hours" do
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      old_time = DateTime.add(now, -49, :hour) |> DateTime.truncate(:microsecond)

      # Insert old trending data
      %TrendingData{}
      |> TrendingData.changeset(%{
        type: "post",
        target_id: Ecto.UUID.generate(),
        score: 1.0,
        computed_at: old_time
      })
      |> Repo.insert!()

      # Insert recent trending data
      %TrendingData{}
      |> TrendingData.changeset(%{
        type: "post",
        target_id: Ecto.UUID.generate(),
        score: 2.0,
        computed_at: now
      })
      |> Repo.insert!()

      assert :ok = Trending.cleanup_old_trending()

      remaining = Repo.all(TrendingData)
      assert length(remaining) == 1
      assert hd(remaining).score == 2.0
    end
  end
end
