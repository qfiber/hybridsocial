defmodule Hybridsocial.FeedsTest do
  use Hybridsocial.DataCase, async: false

  alias Hybridsocial.Feeds
  alias Hybridsocial.Feeds.Visibility
  alias Hybridsocial.Social.{Post, Follow, Block, Mute, Boost}

  setup do
    try do
      Hybridsocial.Cache.flush_pattern("feed:*")
    rescue
      _ -> :ok
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp hashtags(post), do: Hybridsocial.Social.Posts.extract_hashtags(post.content)

  defp create_post(identity, attrs \\ %{}) do
    defaults = %{
      identity_id: identity.id,
      content: "Test post by #{identity.handle}",
      visibility: "public",
      post_type: "text"
    }

    # Mirror Posts.create_post: create_changeset never casts published_at
    # (it's stamped separately), so a raw insert leaves it nil and the
    # post is filtered out of every timeline as "unpublished". Stamp it
    # (and last_activity_at) here so these helper posts behave like real
    # published posts. Tests wanting a scheduled/unpublished post pass
    # published_at: nil explicitly.
    now = DateTime.utc_now()

    %Post{}
    |> Post.create_changeset(Map.merge(defaults, attrs))
    |> Ecto.Changeset.put_change(:published_at, Map.get(attrs, :published_at, now))
    |> Ecto.Changeset.put_change(:last_activity_at, Map.get(attrs, :last_activity_at, now))
    |> Repo.insert!()
    |> tap(&Hybridsocial.Social.Posts.sync_hashtags(&1, hashtags(&1)))
  end

  defp create_follow(follower, followee, status \\ :accepted) do
    %Follow{}
    |> Follow.changeset(%{
      follower_id: follower.id,
      followee_id: followee.id,
      status: status
    })
    |> Repo.insert!()
  end

  defp create_block(blocker, blocked) do
    %Block{}
    |> Block.changeset(%{
      blocker_id: blocker.id,
      blocked_id: blocked.id
    })
    |> Repo.insert!()
  end

  defp create_mute(muter, muted) do
    %Mute{}
    |> Mute.changeset(%{
      muter_id: muter.id,
      muted_id: muted.id
    })
    |> Repo.insert!()
  end

  defp create_boost(identity, post) do
    %Boost{}
    |> Boost.changeset(%{
      identity_id: identity.id,
      post_id: post.id
    })
    |> Repo.insert!()
  end

  # ---------------------------------------------------------------------------
  # Home Timeline
  # ---------------------------------------------------------------------------

  describe "home_timeline/2" do
    test "returns posts from followed accounts" do
      alice = create_user("alice", "alice@example.com")
      bob = create_user("bob", "bob@example.com")
      carol = create_user("carol", "carol@example.com")

      create_follow(alice, bob)

      post_bob = create_post(bob, %{content: "Bob's post"})
      _post_carol = create_post(carol, %{content: "Carol's post"})

      entries = Feeds.home_timeline(alice.id)
      post_ids = Enum.map(entries, fn e -> e.data.id end)

      assert post_bob.id in post_ids
      refute Enum.any?(entries, fn e -> e.data.id == _post_carol.id end)
    end

    test "includes own posts" do
      alice = create_user("alice_own", "alice_own@example.com")
      post = create_post(alice, %{content: "My own post"})

      entries = Feeds.home_timeline(alice.id)
      post_ids = Enum.map(entries, fn e -> e.data.id end)

      assert post.id in post_ids
    end

    test "excludes soft-deleted posts" do
      alice = create_user("alice_del", "alice_del@example.com")
      bob = create_user("bob_del", "bob_del@example.com")
      create_follow(alice, bob)

      post = create_post(bob)

      post
      |> Post.soft_delete_changeset()
      |> Repo.update!()

      entries = Feeds.home_timeline(alice.id)
      assert entries == []
    end

    test "excludes posts from blocked accounts" do
      alice = create_user("alice_block", "alice_block@example.com")
      bob = create_user("bob_block", "bob_block@example.com")
      create_follow(alice, bob)
      create_post(bob)
      create_block(alice, bob)

      entries = Feeds.home_timeline(alice.id)
      assert entries == []
    end

    test "excludes posts from muted accounts" do
      alice = create_user("alice_mute", "alice_mute@example.com")
      bob = create_user("bob_mute", "bob_mute@example.com")
      create_follow(alice, bob)
      create_post(bob)
      create_mute(alice, bob)

      entries = Feeds.home_timeline(alice.id)
      assert entries == []
    end

    test "supports cursor pagination with max_id" do
      alice = create_user("alice_page", "alice_page@example.com")
      bob = create_user("bob_page", "bob_page@example.com")
      create_follow(alice, bob)

      # The cursor is ordering-based, NOT UUID-based: max_id resolves the
      # boundary post's sort key (last_activity_at/published_at, id) and
      # returns rows strictly older than it. So pin distinct timestamps and
      # assert by recency, not by UUID value (which is random and unrelated
      # to feed order). See [[feedback_uuid_cursor_pagination]].
      older = DateTime.add(DateTime.utc_now(), -60, :second)
      newer = DateTime.utc_now()
      post1 = create_post(bob, %{content: "Post 1", published_at: older, last_activity_at: older})
      post2 = create_post(bob, %{content: "Post 2", published_at: newer, last_activity_at: newer})

      all_ids = Feeds.home_timeline(alice.id) |> Enum.map(& &1.data.id)
      assert post1.id in all_ids
      assert post2.id in all_ids

      # Paginating from the newer post returns strictly-older rows: post1, not post2.
      filtered_ids =
        Feeds.home_timeline(alice.id, max_id: post2.id) |> Enum.map(& &1.data.id)

      assert post1.id in filtered_ids
      refute post2.id in filtered_ids
    end

    test "respects limit option" do
      alice = create_user("alice_lim", "alice_lim@example.com")
      bob = create_user("bob_lim", "bob_lim@example.com")
      create_follow(alice, bob)

      for i <- 1..5 do
        create_post(bob, %{content: "Post #{i}"})
      end

      entries = Feeds.home_timeline(alice.id, limit: 3)
      assert length(entries) == 3
    end

    test "includes boosts from followed accounts" do
      alice = create_user("alice_boost", "alice_boost@example.com")
      bob = create_user("bob_boost", "bob_boost@example.com")
      carol = create_user("carol_boost", "carol_boost@example.com")
      create_follow(alice, bob)

      post = create_post(carol, %{content: "Carol's original"})
      _boost = create_boost(bob, post)

      entries = Feeds.home_timeline(alice.id)
      boost_entries = Enum.filter(entries, fn e -> e.type == :boost end)

      assert length(boost_entries) >= 1
    end

    test "pages on from a boost by when it was boosted, not by the boosted post's age" do
      [alice, bob, carol] = for n <- ~w(alice bob carol), do: create_user("#{n}_bpage")
      create_follow(alice, bob)
      ago = &DateTime.add(DateTime.utc_now(), -&1, :hour)

      at = fn row, hours ->
        row |> Ecto.Changeset.change(inserted_at: ago.(hours)) |> Repo.update!()
      end

      old = carol |> create_post() |> at.(100)
      boost = bob |> create_boost(old) |> at.(1)
      between = bob |> create_post() |> at.(2)

      assert [%{data: %{id: id}}] = Feeds.home_timeline(alice.id, limit: 1)
      assert id == boost.id
      assert [%{data: %{id: id}}] = Feeds.home_timeline(alice.id, max_id: boost.id)
      assert id == between.id
    end

    test "shows a post once, however many people boost it, until the window passes" do
      [alice, bob, dave, muted, carol] =
        for n <- ~w(alice bob dave muted carol), do: create_user("#{n}_brepeat")

      for followee <- [bob, dave, muted], do: create_follow(alice, followee)
      Hybridsocial.Social.mute_boosts(alice.id, muted.id)

      at = fn row, hours_ago ->
        time = DateTime.add(DateTime.utc_now(), -hours_ago, :hour)
        row |> Ecto.Changeset.change(inserted_at: time) |> Repo.update!()
      end

      # Boosted twice: the first one stays, and on the next page too. A boost the
      # viewer can't see doesn't count as the first.
      twice = carol |> create_post() |> at.(50)
      _unseen = muted |> create_boost(twice) |> at.(7)
      first = bob |> create_boost(twice) |> at.(6)
      _repeat = dave |> create_boost(twice) |> at.(2)

      # By someone the viewer follows, so already there without the boost.
      own = bob |> create_post() |> at.(5)
      _repeat = dave |> create_boost(own) |> at.(1)

      # Long ago, so worth showing again.
      old = bob |> create_post() |> at.(100)
      again = dave |> create_boost(old) |> at.(3)

      ids = fn opts -> alice.id |> Feeds.home_timeline(opts) |> Enum.map(& &1.data.id) end
      assert ids.([]) == [again.id, own.id, first.id, old.id]
      assert ids.(max_id: again.id) == [own.id, first.id, old.id]
      assert ids.(limit: 2) == [again.id, own.id]
      assert ids.(limit: 3) == [again.id, own.id, first.id]
    end

    test "reads no more pages of boosts than it takes to fill one" do
      [alice, bob, dave, carol] = for n <- ~w(alice bob dave carol), do: create_user("#{n}_bload")
      for followee <- [bob, dave], do: create_follow(alice, followee)

      # Every post is boosted twice, so every page of boosts has repeats.
      for n <- 1..12 do
        post = carol |> create_post()

        for {booster, minutes} <- [{bob, 10 * n + 5}, {dave, 10 * n}] do
          time = DateTime.add(DateTime.utc_now(), -minutes, :minute)

          booster
          |> create_boost(post)
          |> Ecto.Changeset.change(inserted_at: time)
          |> Repo.update!()
        end
      end

      test_pid = self()
      handler = "boost-pages-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:hybridsocial, :repo, :query],
        fn _, _, %{query: query}, _ ->
          if self() == test_pid and query =~ ~r/FROM "boosts" AS b0 INNER JOIN "posts"/,
            do: send(test_pid, :boosts_page)
        end,
        nil
      )

      entries = Feeds.home_timeline(alice.id, limit: 4)
      :telemetry.detach(handler)

      assert entries |> Enum.map(& &1.data.post_id) |> Enum.uniq() |> length() == 4
      assert_received :boosts_page
      assert_received :boosts_page
      refute_received :boosts_page
    end

    test "leaves out boosts the viewer muted, and boosts of blocked or muted authors" do
      [alice, bob, dave, blocked, muted, carol] =
        for n <- ~w(alice bob dave blocked muted carol), do: create_user("#{n}_bfilter")

      for followee <- [bob, dave], do: create_follow(alice, followee)
      create_block(alice, blocked)
      create_mute(alice, muted)
      Hybridsocial.Social.mute_boosts(alice.id, dave.id)

      for author <- [blocked, muted], do: create_boost(bob, create_post(author))
      create_boost(dave, create_post(carol))
      shown = create_boost(bob, create_post(carol))

      assert Feeds.home_timeline(alice.id) |> Enum.map(& &1.data.id) == [shown.id]
    end
  end

  # ---------------------------------------------------------------------------
  # Public Timeline
  # ---------------------------------------------------------------------------

  describe "public_timeline/1" do
    test "returns only public posts" do
      alice = create_user("alice_pub", "alice_pub@example.com")
      public_post = create_post(alice, %{content: "Public", visibility: "public"})

      _private_post =
        create_post(alice, %{content: "Followers only", visibility: "followers"})

      posts = Feeds.public_timeline()
      ids = Enum.map(posts, & &1.id)

      assert public_post.id in ids
      refute _private_post.id in ids
    end

    test "global_timeline pages by post time, even when a boundary post has later activity" do
      author = create_user("global_cursor", "global_cursor@example.com")
      now = DateTime.utc_now()

      [newest, middle, oldest] =
        for hours <- [1, 2, 3] do
          create_post(author, %{content: "#{hours}h"})
          |> Ecto.Changeset.change(published_at: DateTime.add(now, -hours, :hour))
          |> Repo.update!()
        end

      # A reply bumps these posts' last_activity_at. That must not restart the
      # page when one is the cursor, or skip one that hasn't been shown yet.
      for post <- [newest, oldest] do
        post |> Ecto.Changeset.change(last_activity_at: now) |> Repo.update!()
      end

      assert Feeds.global_timeline(max_id: newest.id) |> Enum.map(& &1.id) ==
               [middle.id, oldest.id]
    end

    test "global_timeline with replies pages both ways through posts of the same time" do
      author = create_user("global_replies", "global_replies@example.com")
      at = DateTime.add(DateTime.utc_now(), -1, :hour)
      parent = create_post(author, %{content: "parent"})

      posts =
        [parent | for(_ <- 1..2, do: create_post(author, %{content: "r", parent_id: parent.id}))]
        |> Enum.map(&(&1 |> Ecto.Changeset.change(published_at: at) |> Repo.update!()))

      [first, second, third] = posts |> Enum.map(& &1.id) |> Enum.sort(:desc)

      ids = fn opts ->
        Feeds.global_timeline([include_replies: true] ++ opts) |> Enum.map(& &1.id)
      end

      assert ids.([]) == [first, second, third]
      assert ids.(sort: "oldest") == [third, second, first]
      assert ids.(max_id: first) == [second, third]
      assert ids.(min_id: third) == [first, second]
    end

    test "global_timeline leaves out a post dated in the future" do
      author = create_user("global_future", "global_future@example.com")

      future =
        create_post(author, %{content: "from the future"})
        |> Ecto.Changeset.change(published_at: DateTime.add(DateTime.utc_now(), 7, :day))
        |> Repo.update!()

      refute future.id in (Feeds.global_timeline() |> Enum.map(& &1.id))
    end

    test "sort: \"oldest\" returns public posts in ascending time order" do
      alice = create_user("oldest_a", "oldest_a@example.com")
      t0 = ~U[2026-01-01 00:00:00.000000Z]

      older =
        create_post(alice, %{content: "older", published_at: t0, last_activity_at: t0})

      newer =
        create_post(alice, %{
          content: "newer",
          published_at: DateTime.add(t0, 3600, :second),
          last_activity_at: DateTime.add(t0, 3600, :second)
        })

      ids = Feeds.public_timeline(sort: "oldest", local_only: false) |> Enum.map(& &1.id)

      assert Enum.find_index(ids, &(&1 == older.id)) <
               Enum.find_index(ids, &(&1 == newer.id))
    end

    test "excludes replies by default" do
      alice = create_user("alice_rep", "alice_rep@example.com")
      parent = create_post(alice, %{content: "Parent"})

      _reply =
        create_post(alice, %{content: "Reply", parent_id: parent.id, root_id: parent.id})

      posts = Feeds.public_timeline()
      ids = Enum.map(posts, & &1.id)

      assert parent.id in ids
      refute _reply.id in ids
    end

    test "includes replies when include_replies is true" do
      alice = create_user("alice_rep2", "alice_rep2@example.com")
      parent = create_post(alice, %{content: "Parent"})

      reply =
        create_post(alice, %{content: "Reply", parent_id: parent.id, root_id: parent.id})

      posts = Feeds.public_timeline(include_replies: true)
      ids = Enum.map(posts, & &1.id)

      assert parent.id in ids
      assert reply.id in ids
    end

    test "excludes soft-deleted posts" do
      alice = create_user("alice_pubdel", "alice_pubdel@example.com")
      post = create_post(alice)

      post
      |> Post.soft_delete_changeset()
      |> Repo.update!()

      posts = Feeds.public_timeline()
      ids = Enum.map(posts, & &1.id)

      refute post.id in ids
    end
  end

  # ---------------------------------------------------------------------------
  # Account Timeline
  # ---------------------------------------------------------------------------

  describe "account_timeline/3" do
    test "shows all posts when viewer is the account owner" do
      alice = create_user("alice_own_acct", "alice_own_acct@example.com")
      public_post = create_post(alice, %{content: "Public", visibility: "public"})

      followers_post =
        create_post(alice, %{content: "Followers", visibility: "followers"})

      posts = Feeds.account_timeline(alice.id, alice.id)
      ids = extract_post_ids(posts)

      assert public_post.id in ids
      assert followers_post.id in ids
    end

    test "shows public + followers posts when viewer follows account" do
      alice = create_user("alice_follower", "alice_follower@example.com")
      bob = create_user("bob_follower", "bob_follower@example.com")
      create_follow(bob, alice)

      public_post = create_post(alice, %{content: "Public", visibility: "public"})
      followers_post = create_post(alice, %{content: "Followers", visibility: "followers"})

      posts = Feeds.account_timeline(alice.id, bob.id)
      ids = extract_post_ids(posts)

      assert public_post.id in ids
      assert followers_post.id in ids
    end

    test "shows only public posts for non-followers" do
      alice = create_user("alice_nofol", "alice_nofol@example.com")
      bob = create_user("bob_nofol", "bob_nofol@example.com")

      public_post = create_post(alice, %{content: "Public", visibility: "public"})

      _followers_post =
        create_post(alice, %{content: "Followers", visibility: "followers"})

      posts = Feeds.account_timeline(alice.id, bob.id)
      ids = extract_post_ids(posts)

      assert public_post.id in ids
      refute _followers_post.id in ids
    end

    test "returns empty when viewer is blocked" do
      alice = create_user("alice_blk", "alice_blk@example.com")
      bob = create_user("bob_blk", "bob_blk@example.com")
      create_post(alice, %{content: "Blocked"})
      create_block(alice, bob)

      posts = Feeds.account_timeline(alice.id, bob.id)
      assert posts == []
    end

    test "shows only public posts for unauthenticated viewer" do
      alice = create_user("alice_anon", "alice_anon@example.com")
      public_post = create_post(alice, %{content: "Public", visibility: "public"})

      _followers_post =
        create_post(alice, %{content: "Followers", visibility: "followers"})

      posts = Feeds.account_timeline(alice.id)
      ids = extract_post_ids(posts)

      assert public_post.id in ids
      refute _followers_post.id in ids
    end
  end

  # ---------------------------------------------------------------------------
  # Hashtag Timeline
  # ---------------------------------------------------------------------------

  describe "hashtag_timeline/2" do
    test "returns public posts matching the hashtag" do
      alice = create_user("alice_tag", "alice_tag@example.com")
      tagged = create_post(alice, %{content: "Hello #elixir world"})
      _untagged = create_post(alice, %{content: "Hello world"})

      posts = Feeds.hashtag_timeline("elixir")
      ids = Enum.map(posts, & &1.id)

      assert tagged.id in ids
      refute _untagged.id in ids
    end

    test "matches the whole tag in any casing, and follows edits" do
      alice = create_user("alice_tag3", "alice_tag3@example.com")
      post = create_post(alice, %{content: "Try #Linux"})
      longer = create_post(alice, %{content: "Try #linuxmint"})

      assert Enum.map(Feeds.hashtag_timeline("LINUX"), & &1.id) == [post.id]

      {:ok, _} =
        Hybridsocial.Social.Posts.edit_post(post.id, alice.id, %{"content" => "Try #bsd"})

      assert Feeds.hashtag_timeline("linux") == []
      assert Enum.map(Feeds.hashtag_timeline("bsd"), & &1.id) == [post.id]
      assert Enum.map(Feeds.hashtag_timeline("linuxmint"), & &1.id) == [longer.id]
    end

    test "only includes public posts" do
      alice = create_user("alice_tag2", "alice_tag2@example.com")

      _private =
        create_post(alice, %{
          content: "Hello #elixir",
          visibility: "followers"
        })

      posts = Feeds.hashtag_timeline("elixir")
      assert posts == []
    end
  end

  # ---------------------------------------------------------------------------
  # Visibility
  # ---------------------------------------------------------------------------

  describe "paging by date" do
    # Every page after the first starts at the last post of the one before.
    defp scroll(feed, opts \\ [limit: 4]) do
      case Enum.map(feed.(opts), & &1.id) do
        [] -> []
        ids -> ids ++ scroll(feed, limit: 4, max_id: List.last(ids))
      end
    end

    test "shows every post once, also those with a recent reply or a pin" do
      [alice, page] = for n <- ~w(alice page), do: create_user("paging_#{n}")
      {:ok, group} = Hybridsocial.Groups.create_group(alice.id, %{"name" => "Paging"})
      list = Repo.insert!(%Hybridsocial.Social.List{identity_id: alice.id, name: "Paging"})

      Repo.insert!(%Hybridsocial.Social.ListMember{
        list_id: list.id,
        target_identity_id: alice.id
      })

      now = DateTime.utc_now()

      posts =
        for i <- 1..10 do
          alice
          |> create_post(%{content: "#paging #{i}"})
          |> Ecto.Changeset.change(
            group_id: group.id,
            page_id: page.id,
            inserted_at: DateTime.add(now, -i, :hour),
            last_activity_at: if(rem(i, 4) == 0, do: now, else: DateTime.add(now, -i, :hour))
          )
          |> Repo.update!()
        end

      newest_first = Enum.map(posts, & &1.id)
      assert scroll(&Feeds.hashtag_timeline("paging", &1)) == newest_first
      assert scroll(&(list.id |> Feeds.list_timeline(alice.id, &1) |> elem(1))) == newest_first

      {pinned, others} = posts |> List.pop_at(8)
      pinned |> Ecto.Changeset.change(is_pinned: true) |> Repo.update!()
      pinned_first = [pinned.id | Enum.map(others, & &1.id)]

      assert scroll(&(group.id |> Feeds.group_timeline(alice.id, &1) |> elem(1))) == pinned_first

      of_page = from(p in Post, where: p.page_id == ^page.id, limit: 4)
      assert scroll(&(of_page |> Feeds.pinned_first(&1) |> Repo.all())) == pinned_first
    end
  end

  describe "Visibility.visible_to?/2" do
    test "public posts are always visible" do
      alice = create_user("alice_vis", "alice_vis@example.com")
      bob = create_user("bob_vis", "bob_vis@example.com")
      post = create_post(alice, %{visibility: "public"})

      assert Visibility.visible_to?(post, bob.id)
    end

    test "author can always see own posts" do
      alice = create_user("alice_vis2", "alice_vis2@example.com")
      post = create_post(alice, %{visibility: "followers"})

      assert Visibility.visible_to?(post, alice.id)
    end

    test "followers posts visible to followers" do
      alice = create_user("alice_vis3", "alice_vis3@example.com")
      bob = create_user("bob_vis3", "bob_vis3@example.com")
      create_follow(bob, alice)
      post = create_post(alice, %{visibility: "followers"})

      assert Visibility.visible_to?(post, bob.id)
    end

    test "followers posts not visible to non-followers" do
      alice = create_user("alice_vis4", "alice_vis4@example.com")
      bob = create_user("bob_vis4", "bob_vis4@example.com")
      post = create_post(alice, %{visibility: "followers"})

      refute Visibility.visible_to?(post, bob.id)
    end

    test "not visible to nil viewer" do
      alice = create_user("alice_vis5", "alice_vis5@example.com")
      post = create_post(alice, %{visibility: "followers"})

      refute Visibility.visible_to?(post, nil)
    end

    test "group visibility is visible to group members" do
      # visible_to? for group posts is no longer a stub — it checks real
      # membership (Groups.member?). A group post with a group the viewer
      # belongs to is visible; one with no group_id is not.
      alice = create_user("alice_grp", "alice_grp@example.com")
      bob = create_user("bob_grp", "bob_grp@example.com")
      {:ok, group} = Hybridsocial.Groups.create_group(alice.id, %{"name" => "Grp"})
      {:ok, _} = Hybridsocial.Groups.join_group(group.id, bob.id)
      post = create_post(alice, %{visibility: "group", group_id: group.id})

      assert Visibility.visible_to?(post, bob.id)
    end

    test "direct visibility returns false (stub)" do
      alice = create_user("alice_dm", "alice_dm@example.com")
      bob = create_user("bob_dm", "bob_dm@example.com")
      post = create_post(alice, %{visibility: "direct"})

      refute Visibility.visible_to?(post, bob.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp extract_post_ids(entries) do
    Enum.map(entries, fn
      %{type: :post, data: post} -> post.id
      %{type: :boost, data: boost} -> boost.post_id
      %Post{} = post -> post.id
    end)
  end

  # An index on an expression is only used while the query has that very expression.
  test "the timelines' queries match their indexes" do
    viewer = create_user("indexed")
    test = self()

    handler = fn _, _, meta, _ ->
      if self() == test, do: send(test, {:query, meta.query, meta.params})
    end

    :telemetry.attach("timeline-indexes", [:hybridsocial, :repo, :query], handler, nil)
    Feeds.home_timeline(viewer.id, [])
    Feeds.public_timeline(viewer_id: viewer.id)
    Feeds.global_timeline(viewer_id: viewer.id)
    Feeds.global_timeline(viewer_id: viewer.id, include_replies: true)
    :telemetry.detach("timeline-indexes")

    Repo.query!("SET LOCAL enable_seqscan = off")
    Repo.query!("SET LOCAL enable_sort = off")
    plans = explain_all("")

    for index <- ~w(posts_home_index posts_public_timeline_index posts_published_at_index),
        do: assert(plans =~ index)
  end

  defp explain_all(plans) do
    receive do
      {:query, sql, params} ->
        explain_all(
          plans <> inspect(Repo.query!("EXPLAIN " <> sql, params).rows, limit: :infinity)
        )
    after
      0 -> plans
    end
  end
end
