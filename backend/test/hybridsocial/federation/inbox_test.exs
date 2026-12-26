defmodule Hybridsocial.Federation.InboxTest do
  use Hybridsocial.DataCase, async: true

  alias Hybridsocial.Federation.Inbox
  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Social
  alias Hybridsocial.Social.{Post, Posts}

  # Helper to create a local identity
  defp create_local_identity(handle) do
    %Identity{}
    |> Identity.create_changeset(%{
      "type" => "user",
      "handle" => handle,
      "display_name" => "Local User"
    })
    |> Repo.insert!()
  end

  # Helper to create a remote identity stub
  defp create_remote_identity(ap_id, handle) do
    id = Ecto.UUID.generate()

    %Identity{}
    |> Ecto.Changeset.cast(
      %{
        id: id,
        type: "user",
        handle: handle,
        # `is_local` defaults to true on the schema; the real resolver
        # always sets it false for a fetched actor (every one of the
        # 17k remote rows in production has it false), so the fixture
        # has to as well or it isn't modelling a remote identity.
        is_local: false,
        ap_actor_url: ap_id,
        inbox_url: "#{ap_id}/inbox",
        outbox_url: "#{ap_id}/outbox",
        followers_url: "#{ap_id}/followers"
      },
      [:id, :type, :handle, :is_local, :ap_actor_url, :inbox_url, :outbox_url, :followers_url]
    )
    |> Ecto.Changeset.validate_required([:type, :handle])
    |> Ecto.Changeset.unique_constraint(:handle)
    |> Repo.insert!()
  end

  # Helper to create a local post
  defp create_local_post(identity) do
    {:ok, post} =
      Posts.create_post(identity.id, %{
        "content" => "Hello from local!",
        "post_type" => "text",
        "visibility" => "public"
      })

    post
  end

  defp base_url, do: HybridsocialWeb.Endpoint.url()

  describe "process/1 - Follow" do
    test "creates a follow relationship for a valid Follow activity" do
      local = create_local_identity("follow_target")
      remote_ap_id = "https://remote.example/users/alice"

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/follow-1",
        "type" => "Follow",
        "actor" => remote_ap_id,
        "object" => "#{base_url()}/actors/#{local.id}"
      }

      assert {:ok, %{follow: follow}} = Inbox.process(activity)
      assert follow.followee_id == local.id
      assert follow.status == :accepted
    end

    test "creates a pending follow for a locked account" do
      local =
        %Identity{}
        |> Identity.create_changeset(%{
          "type" => "user",
          "handle" => "locked_user",
          "is_locked" => true
        })
        |> Repo.insert!()

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/follow-2",
        "type" => "Follow",
        "actor" => "https://remote.example/users/bob",
        "object" => "#{base_url()}/actors/#{local.id}"
      }

      assert {:ok, %{follow: follow}} = Inbox.process(activity)
      assert follow.status == :pending
    end

    test "returns error for invalid follow activity" do
      # Containment runs first and rejects activities with no actor before
      # dispatch ever sees the malformed Follow.
      assert {:error, :missing_actor} = Inbox.process(%{"type" => "Follow"})
    end
  end

  # Members imported from the old server keep their /users/:nickname URL.
  describe "members with an imported /users/ URL" do
    setup do
      [first, newest] =
        for handle <- ["imported_first", "imported_newest"] do
          handle
          |> create_local_identity()
          |> Ecto.Changeset.change(ap_actor_url: "#{base_url()}/users/#{handle}")
          |> Repo.update!()
        end

      remote = create_remote_identity("https://remote.example/users/popular", "popular_remote")
      %{first: first, newest: newest, remote: remote}
    end

    defp pending_follows(followers, remote) do
      for follower <- followers do
        Repo.insert!(%Social.Follow{
          follower_id: follower.id,
          followee_id: remote.id,
          status: :pending
        })
      end
    end

    defp answer(type, remote, follow) do
      Inbox.process(%{
        "id" => "https://remote.example/activities/#{System.unique_integer([:positive])}",
        "type" => type,
        "actor" => remote.ap_actor_url,
        "object" => follow
      })
    end

    test "an Accept or a Reject settles the follow it names", ctx do
      [first, newest] = pending_follows([ctx.first, ctx.newest], ctx.remote)

      follow =
        Hybridsocial.Federation.ActivityBuilder.build_follow(ctx.first, ctx.remote.ap_actor_url)

      assert {:ok, _} = answer("Accept", ctx.remote, follow)
      assert Repo.reload!(first).status == :accepted
      assert Repo.reload!(newest).status == :pending

      # Some servers send only the id of our Follow.
      assert {:ok, _} = answer("Reject", ctx.remote, follow["id"])
      assert Repo.reload!(first).status == :rejected
      assert Repo.reload!(newest).status == :pending
    end

    test "an answer to a follow we can't place changes nothing", ctx do
      follows = pending_follows([ctx.first, ctx.newest], ctx.remote)

      for object <- [
            "https://remote.example/follows/1",
            %{"type" => "Follow", "id" => "x", "actor" => "#{base_url()}/users/nobody"}
          ],
          do: assert({:error, :follow_not_found} = answer("Reject", ctx.remote, object))

      assert Enum.all?(follows, &(Repo.reload!(&1).status == :pending))
    end

    test "can be followed and unfollowed", ctx do
      follow = %{
        "id" => "https://remote.example/activities/follow-imported",
        "type" => "Follow",
        "actor" => ctx.remote.ap_actor_url,
        "object" => ctx.first.ap_actor_url
      }

      assert {:ok, %{follow: %{status: :accepted, followee_id: followee_id}}} =
               Inbox.process(follow)

      assert followee_id == ctx.first.id

      assert {:ok, :unfollowed} =
               Inbox.process(%{
                 "id" => "https://remote.example/activities/undo-imported",
                 "type" => "Undo",
                 "actor" => ctx.remote.ap_actor_url,
                 "object" => follow
               })
    end

    test "a remote member's URL is not taken for one of ours", ctx do
      refute Hybridsocial.Federation.LocalUrl.get_local_actor(ctx.remote.ap_actor_url)
      refute Hybridsocial.Federation.LocalUrl.get_local_actor("#{base_url()}/actors/not-a-uuid")
    end
  end

  describe "process/1 - Accept" do
    test "accepts a pending follow" do
      local = create_local_identity("accept_follower")
      remote = create_remote_identity("https://remote.example/users/charlie", "charlie_remote")

      # Create a pending follow (local follows remote)
      {:ok, _follow} =
        %Social.Follow{}
        |> Social.Follow.changeset(%{
          follower_id: local.id,
          followee_id: remote.id,
          status: :pending
        })
        |> Repo.insert()

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/accept-1",
        "type" => "Accept",
        "actor" => remote.ap_actor_url,
        "object" => %{
          "type" => "Follow",
          "id" => "https://local.example/activities/follow-orig",
          "actor" => "#{base_url()}/actors/#{local.id}",
          "object" => remote.ap_actor_url
        }
      }

      assert {:ok, accepted_follow} = Inbox.process(activity)
      assert accepted_follow.status == :accepted
    end
  end

  describe "process/1 - Reject" do
    test "rejects a pending follow" do
      local = create_local_identity("reject_follower")
      remote = create_remote_identity("https://remote.example/users/dave", "dave_remote")

      {:ok, _follow} =
        %Social.Follow{}
        |> Social.Follow.changeset(%{
          follower_id: local.id,
          followee_id: remote.id,
          status: :pending
        })
        |> Repo.insert()

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/reject-1",
        "type" => "Reject",
        "actor" => remote.ap_actor_url,
        "object" => %{
          "type" => "Follow",
          "id" => "https://local.example/activities/follow-orig-2",
          "actor" => "#{base_url()}/actors/#{local.id}",
          "object" => remote.ap_actor_url
        }
      }

      assert {:ok, rejected_follow} = Inbox.process(activity)
      assert rejected_follow.status == :rejected
    end
  end

  describe "process/1 - Create" do
    test "creates a local post for a remote Note" do
      remote_ap_id = "https://remote.example/users/eve"

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/create-1",
        "type" => "Create",
        "actor" => remote_ap_id,
        "object" => %{
          "id" => "https://remote.example/objects/note-1",
          "type" => "Note",
          "content" => "<p>Hello from remote!</p>",
          "attributedTo" => remote_ap_id,
          "published" => "2026-03-22T10:00:00Z",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "cc" => ["https://remote.example/users/eve/followers"]
        }
      }

      assert {:ok, post} = Inbox.process(activity)
      assert post.content_html == "<p>Hello from remote!</p>"
      assert post.ap_id == "https://remote.example/objects/note-1"
      assert post.visibility == "public"
    end

    test "extracts hashtags from a remote Note (AP tag array + body) so it can trend" do
      remote_ap_id = "https://remote.example/users/tagger"

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/create-tags",
        "type" => "Create",
        "actor" => remote_ap_id,
        "object" => %{
          "id" => "https://remote.example/objects/note-tags",
          "type" => "Note",
          # #elixir appears inline in the body; #Federation only in the
          # authoritative AP `tag` array — both must be linked.
          "content" => "<p>Loving #elixir and the fediverse</p>",
          "attributedTo" => remote_ap_id,
          "published" => "2026-03-22T10:00:00Z",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "tag" => [
            %{"type" => "Mention", "name" => "@someone"},
            %{
              "type" => "Hashtag",
              "name" => "#Federation",
              "href" => "https://remote.example/t/federation"
            },
            %{
              "type" => "Hashtag",
              "name" => "#elixir",
              "href" => "https://remote.example/t/elixir"
            }
          ]
        }
      }

      assert {:ok, post} = Inbox.process(activity)

      names =
        from(h in Hybridsocial.Social.Hashtag,
          join: ph in "post_hashtags",
          on: ph.hashtag_id == h.id,
          where: ph.post_id == type(^post.id, :binary_id),
          select: h.name
        )
        |> Repo.all()
        |> Enum.sort()

      # Remote posts now populate post_hashtags — the join the trending
      # query reads — so federated content can trend just like local.
      assert names == ["elixir", "federation"]

      # Display casing comes from the authoritative AP tag entry.
      assert Repo.get_by(Hybridsocial.Social.Hashtag, name: "federation").display_name ==
               "Federation"
    end

    test "a reply mentioning an imported account notifies it once, as a reply" do
      author =
        create_local_identity("imported_author")
        |> Ecto.Changeset.change(ap_actor_url: "#{base_url()}/users/imported_author")
        |> Repo.update!()

      parent = create_local_post(author)
      replier = create_remote_identity("https://remote.example/users/replier", "replier_remote")

      activity = %{
        "id" => "https://remote.example/activities/reply-1",
        "type" => "Create",
        "actor" => replier.ap_actor_url,
        "object" => %{
          "id" => "https://remote.example/objects/reply-1",
          "type" => "Note",
          "content" => "<p>@imported_author hi</p>",
          "attributedTo" => replier.ap_actor_url,
          "inReplyTo" => "#{base_url()}/posts/#{parent.id}",
          "published" => "2026-03-22T10:00:00Z",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "tag" => [%{"type" => "Mention", "href" => author.ap_actor_url}]
        }
      }

      assert {:ok, reply} = Inbox.process(activity)

      assert [%{type: "reply", target_id: target_id}] =
               Hybridsocial.Notifications.list_notifications(author.id)

      assert target_id == reply.id
    end

    test "does not create duplicate posts" do
      remote_ap_id = "https://remote.example/users/frank"

      object = %{
        "id" => "https://remote.example/objects/note-dup",
        "type" => "Note",
        "content" => "Duplicate test",
        "attributedTo" => remote_ap_id,
        "published" => "2026-03-22T11:00:00Z",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/create-dup",
        "type" => "Create",
        "actor" => remote_ap_id,
        "object" => object
      }

      assert {:ok, post1} = Inbox.process(activity)
      assert {:ok, post2} = Inbox.process(activity)
      assert post1.id == post2.id
    end

    test "returns error when object is a string reference" do
      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/create-ref",
        "type" => "Create",
        "actor" => "https://remote.example/users/grace",
        "object" => "https://remote.example/objects/note-ref"
      }

      # CreateValidator now rejects this earlier in the pipeline as
      # validation_failed; the dispatch-layer :object_must_be_embedded
      # is unreachable.
      assert {:error, {:validation_failed, _}} = Inbox.process(activity)
    end

    test "increments the parent's reply_count for a federated reply to a local post" do
      local = create_local_identity("reply_target")
      parent = create_local_post(local)
      assert Repo.get!(Post, parent.id).reply_count == 0

      remote = create_remote_identity("https://remote.example/users/replier", "replier_remote")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/reply-1",
        "type" => "Create",
        "actor" => remote.ap_actor_url,
        "object" => %{
          "id" => "https://remote.example/objects/reply-1",
          "type" => "Note",
          "content" => "<p>Nice post!</p>",
          "attributedTo" => remote.ap_actor_url,
          "inReplyTo" => "#{base_url()}/objects/#{parent.id}",
          "published" => "2026-03-22T12:00:00Z",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert {:ok, reply} = Inbox.process(activity)
      assert reply.parent_id == parent.id
      # Without the fix the count stayed at 0, so the global feed rendered
      # "0 comments" on posts that had federated replies.
      assert Repo.get!(Post, parent.id).reply_count == 1
    end

    test "decrements the parent's reply_count when a federated reply is deleted" do
      local = create_local_identity("reply_del_target")
      parent = create_local_post(local)

      remote =
        create_remote_identity("https://remote.example/users/delreplier", "delreplier_remote")

      reply_activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/reply-del",
        "type" => "Create",
        "actor" => remote.ap_actor_url,
        "object" => %{
          "id" => "https://remote.example/objects/reply-del",
          "type" => "Note",
          "content" => "<p>Reply to be deleted</p>",
          "attributedTo" => remote.ap_actor_url,
          "inReplyTo" => "#{base_url()}/objects/#{parent.id}",
          "published" => "2026-03-22T12:30:00Z",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert {:ok, _reply} = Inbox.process(reply_activity)
      assert Repo.get!(Post, parent.id).reply_count == 1

      delete_activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/reply-del-delete",
        "type" => "Delete",
        "actor" => remote.ap_actor_url,
        "object" => "https://remote.example/objects/reply-del"
      }

      assert {:ok, _deleted} = Inbox.process(delete_activity)
      assert Repo.get!(Post, parent.id).reply_count == 0
    end

    test "streams a new top-level public remote post to the public timeline" do
      # Without this the (federated) Global feed never shows new posts nor
      # ticks its "N new posts" banner — only local posts reached the stream.
      Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "timeline:public")
      remote_ap_id = "https://remote.example/users/streamer"
      create_remote_identity(remote_ap_id, "streamer_remote")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/create-stream-1",
        "type" => "Create",
        "actor" => remote_ap_id,
        "object" => %{
          "id" => "https://remote.example/objects/stream-note-1",
          "type" => "Note",
          "content" => "<p>Streamed remote post</p>",
          "attributedTo" => remote_ap_id,
          "published" => "2026-03-22T10:00:00Z",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert {:ok, post} = Inbox.process(activity)
      # Match on this post's id: "timeline:public" is a global topic, so any
      # other async test publishing a post also lands in this mailbox.
      post_id = post.id
      assert_receive %{event: "update", payload: %{id: ^post_id}}, 1000
    end

    test "does NOT stream a remote reply to the public timeline" do
      Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "timeline:public")
      remote_ap_id = "https://remote.example/users/streamreplier"
      create_remote_identity(remote_ap_id, "streamreplier_remote")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/create-stream-reply-1",
        "type" => "Create",
        "actor" => remote_ap_id,
        "object" => %{
          "id" => "https://remote.example/objects/stream-reply-1",
          "type" => "Note",
          "content" => "<p>A reply</p>",
          "attributedTo" => remote_ap_id,
          # inReplyTo makes parent_ap_id non-nil -> it's a reply -> not streamed.
          "inReplyTo" => "https://remote.example/objects/some-parent",
          "published" => "2026-03-22T10:00:00Z",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"]
        }
      }

      assert {:ok, reply} = Inbox.process(activity)
      # Same global-topic caveat as above: refuse only *this* reply, otherwise a
      # post broadcast by a concurrent async test fails the refutation.
      reply_id = reply.id
      refute_receive %{event: "update", payload: %{id: ^reply_id}}, 300
    end
  end

  describe "process/1 - Update (poll-vote contract)" do
    test "a poll-vote Question Update refreshes tallies and returns {:ok, _}" do
      # Regression: Mastodon broadcasts an Update on every poll vote. The
      # Question handler returned bare `:ok`, which bubbled up and crashed
      # the inbox controller's `with {:ok, _result} <- Inbox.process(..)`
      # (WithClauseError: no with clause matching: :ok) — the sender saw a
      # 500 on every vote. Inbox.process must return the `{:ok, _}` contract.
      remote_ap_id = "https://remote.example/users/pollster"
      _remote = create_remote_identity(remote_ap_id, "pollster_remote")
      question_id = "https://remote.example/objects/poll-1"

      option = fn name, total ->
        %{
          "type" => "Note",
          "name" => name,
          "replies" => %{"type" => "Collection", "totalItems" => total}
        }
      end

      create = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/create-poll-1",
        "type" => "Create",
        "actor" => remote_ap_id,
        "object" => %{
          "id" => question_id,
          "type" => "Question",
          "content" => "<p>Favourite colour?</p>",
          "attributedTo" => remote_ap_id,
          "published" => "2026-03-22T10:00:00Z",
          "endTime" => "2026-12-31T00:00:00Z",
          "votersCount" => 2,
          "oneOf" => [option.("Red", 1), option.("Blue", 1)],
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "cc" => ["#{remote_ap_id}/followers"]
        }
      }

      assert {:ok, _post} = Inbox.process(create)

      update = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/update-poll-1",
        "type" => "Update",
        "actor" => remote_ap_id,
        "object" => %{
          "id" => question_id,
          "type" => "Question",
          "attributedTo" => remote_ap_id,
          "votersCount" => 5,
          "oneOf" => [option.("Red", 3), option.("Blue", 2)]
        }
      }

      assert {:ok, _} = Inbox.process(update)
    end
  end

  describe "process/1 - Like" do
    test "creates a like reaction on a local post" do
      local = create_local_identity("like_target")
      post = create_local_post(local)
      remote = create_remote_identity("https://remote.example/users/hank", "hank_remote")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/like-1",
        "type" => "Like",
        "actor" => remote.ap_actor_url,
        "object" => "#{base_url()}/objects/#{post.id}"
      }

      assert {:ok, reaction} = Inbox.process(activity)
      assert reaction.type == "like"
      assert reaction.post_id == post.id
    end
  end

  describe "process/1 - EmojiReact" do
    test "creates a reaction with mapped emoji type" do
      local = create_local_identity("emoji_target")
      post = create_local_post(local)
      remote = create_remote_identity("https://remote.example/users/iris", "iris_remote")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/react-1",
        "type" => "EmojiReact",
        "actor" => remote.ap_actor_url,
        "object" => "#{base_url()}/objects/#{post.id}",
        "content" => "\u2764\uFE0F"
      }

      assert {:ok, reaction} = Inbox.process(activity)
      assert reaction.type == "love"
    end
  end

  describe "process/1 - Announce" do
    test "creates a boost on a local post" do
      local = create_local_identity("boost_target")
      post = create_local_post(local)
      remote = create_remote_identity("https://remote.example/users/jake", "jake_remote")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/announce-1",
        "type" => "Announce",
        "actor" => remote.ap_actor_url,
        "object" => "#{base_url()}/objects/#{post.id}"
      }

      assert {:ok, boost} = Inbox.process(activity)
      assert boost.post_id == post.id
    end
  end

  describe "process/1 - Delete" do
    test "soft-deletes a remote post" do
      remote = create_remote_identity("https://remote.example/users/kate", "kate_remote")

      # Create a post attributed to the remote identity
      {:ok, _post} =
        %Post{}
        |> Post.create_changeset(%{
          "content" => "To be deleted",
          "identity_id" => remote.id,
          "ap_id" => "https://remote.example/objects/delete-me"
        })
        |> Ecto.Changeset.put_change(
          :published_at,
          DateTime.utc_now() |> DateTime.truncate(:microsecond)
        )
        |> Ecto.Changeset.put_change(
          :edit_expires_at,
          DateTime.add(DateTime.utc_now(), 86400, :second) |> DateTime.truncate(:microsecond)
        )
        |> Repo.insert()

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/delete-1",
        "type" => "Delete",
        "actor" => remote.ap_actor_url,
        "object" => "https://remote.example/objects/delete-me"
      }

      assert {:ok, deleted_post} = Inbox.process(activity)
      assert deleted_post.deleted_at != nil
    end

    test "returns :already_deleted for unknown posts" do
      remote = create_remote_identity("https://remote.example/users/lee", "lee_remote")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/delete-2",
        "type" => "Delete",
        "actor" => remote.ap_actor_url,
        "object" => "https://remote.example/objects/nonexistent"
      }

      assert {:ok, :already_deleted} = Inbox.process(activity)
    end

    test "an actor deleting itself retires the account and its follows" do
      remote = create_remote_identity("https://remote.example/users/quits", "quits_remote")
      local = create_user("staysput", "staysput@example.com")
      {:ok, _} = Hybridsocial.Social.follow(remote.id, local.id)

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/delete-self",
        "type" => "Delete",
        "actor" => remote.ap_actor_url,
        # Object == actor: the account-closed broadcast. This used to
        # fall through to the post lookup and report :already_deleted,
        # leaving the follow (and the endless dead letters) behind.
        "object" => remote.ap_actor_url
      }

      assert {:ok, stats} = Inbox.process(activity)
      assert stats.follows_removed == 1

      assert Repo.aggregate(Hybridsocial.Social.Follow, :count) == 0
    end
  end

  describe "process/1 - Update" do
    test "updates a remote actor's identity" do
      remote = create_remote_identity("https://remote.example/users/mike", "mike_remote")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/update-1",
        "type" => "Update",
        "actor" => remote.ap_actor_url,
        "object" => %{
          "id" => remote.ap_actor_url,
          "type" => "Person",
          "name" => "Mike Updated",
          "preferredUsername" => "mike",
          "inbox" => "#{remote.ap_actor_url}/inbox"
        }
      }

      assert {:ok, updated} = Inbox.process(activity)
      assert updated.display_name == "Mike Updated"

      # Our members' limit of 50 isn't theirs; the column holds 255.
      long = put_in(activity, ["object", "name"], String.duplicate("م", 300))
      assert {:ok, updated} = Inbox.process(long)
      assert String.length(updated.display_name) == 255
    end

    test "an edited remote post moves to its new hashtag timeline" do
      remote = create_remote_identity("https://remote.example/users/tess", "tess_remote")
      note_id = "https://remote.example/objects/tagged-1"

      activity = fn type, body ->
        %{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => "https://remote.example/activities/#{type}-tagged-1",
          "type" => type,
          "actor" => remote.ap_actor_url,
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "object" => %{
            "id" => note_id,
            "type" => "Note",
            "attributedTo" => remote.ap_actor_url,
            "to" => ["https://www.w3.org/ns/activitystreams#Public"],
            "published" => DateTime.to_iso8601(DateTime.utc_now()),
            "content" => body
          }
        }
      end

      assert {:ok, _} = Inbox.process(activity.("Create", "<p>about #before</p>"))
      assert [%{ap_id: ^note_id}] = Hybridsocial.Feeds.hashtag_timeline("before")

      assert {:ok, _} = Inbox.process(activity.("Update", "<p>about #after</p>"))
      assert Hybridsocial.Feeds.hashtag_timeline("before") == []
      assert [%{ap_id: ^note_id}] = Hybridsocial.Feeds.hashtag_timeline("after")
    end
  end

  describe "process/1 - interoperability" do
    @public "https://www.w3.org/ns/activitystreams#Public"

    defp note_activity(type, remote, note) do
      %{
        "id" => "#{note["id"]}/#{type}",
        "type" => type,
        "actor" => remote.ap_actor_url,
        "to" => @public,
        "object" =>
          Map.merge(
            %{
              "type" => "Note",
              "attributedTo" => remote.ap_actor_url,
              "to" => @public,
              "published" => DateTime.to_iso8601(DateTime.utc_now())
            },
            note
          )
      }
    end

    test "accepts a single string as `to`, and an ISO 8601 media duration" do
      remote = create_remote_identity("https://remote.example/users/ida", "ida_remote")

      attachment = %{
        "type" => "Video",
        "mediaType" => "video/mp4",
        "url" => "https://remote.example/v.mp4",
        "duration" => "PT1M30S"
      }

      note = %{
        "id" => "https://remote.example/n/1",
        "content" => "hi",
        "attachment" => attachment
      }

      assert {:ok, post} = Inbox.process(note_activity("Create", remote, note))
      assert post.visibility == "public"
      assert Repo.get_by!(Hybridsocial.Media.MediaFile, post_id: post.id).duration == 90.0
    end

    test "applies a remote edit after our own edit window has closed" do
      remote = create_remote_identity("https://remote.example/users/jon", "jon_remote")
      note = %{"id" => "https://remote.example/n/2", "content" => "before"}
      assert {:ok, post} = Inbox.process(note_activity("Create", remote, note))

      past = DateTime.add(DateTime.utc_now(), -3600)
      Repo.update!(Ecto.Changeset.change(post, edit_expires_at: past))

      edit = %{note | "content" => "after"}
      assert {:ok, updated} = Inbox.process(note_activity("Update", remote, edit))
      assert updated.content == "after"
    end
  end

  describe "process/1 - Block" do
    test "creates a block relationship" do
      local = create_local_identity("block_target")
      remote = create_remote_identity("https://remote.example/users/nancy", "nancy_remote")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/block-1",
        "type" => "Block",
        "actor" => remote.ap_actor_url,
        "object" => "#{base_url()}/actors/#{local.id}"
      }

      assert {:ok, _block} = Inbox.process(activity)
      assert Social.blocked?(remote.id, local.id)
    end
  end

  describe "process/1 - Undo" do
    test "undoes a follow" do
      local = create_local_identity("undo_follow_target")
      remote = create_remote_identity("https://remote.example/users/otto", "otto_remote")

      # Create a follow first
      {:ok, _follow} = Social.follow(remote.id, local.id)
      assert Social.following?(remote.id, local.id)

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/undo-1",
        "type" => "Undo",
        "actor" => remote.ap_actor_url,
        "object" => %{
          "type" => "Follow",
          "id" => "https://remote.example/activities/follow-orig",
          "actor" => remote.ap_actor_url,
          "object" => "#{base_url()}/actors/#{local.id}"
        }
      }

      assert {:ok, :unfollowed} = Inbox.process(activity)
      refute Social.following?(remote.id, local.id)
    end

    test "undoes a like" do
      local = create_local_identity("undo_like_target")
      post = create_local_post(local)
      remote = create_remote_identity("https://remote.example/users/pat", "pat_remote")

      # Create a like first
      {:ok, _reaction} = Posts.react(post.id, remote.id, "like")

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/undo-2",
        "type" => "Undo",
        "actor" => remote.ap_actor_url,
        "object" => %{
          "type" => "Like",
          "id" => "https://remote.example/activities/like-orig",
          "actor" => remote.ap_actor_url,
          "object" => "#{base_url()}/objects/#{post.id}"
        }
      }

      assert {:ok, _} = Inbox.process(activity)
    end

    test "undoes a boost" do
      local = create_local_identity("undo_boost_target")
      post = create_local_post(local)
      remote = create_remote_identity("https://remote.example/users/quinn", "quinn_remote")

      {:ok, _boost} = Posts.boost(post.id, remote.id)

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/undo-3",
        "type" => "Undo",
        "actor" => remote.ap_actor_url,
        "object" => %{
          "type" => "Announce",
          "id" => "https://remote.example/activities/announce-orig",
          "actor" => remote.ap_actor_url,
          "object" => "#{base_url()}/objects/#{post.id}"
        }
      }

      assert {:ok, _} = Inbox.process(activity)
    end

    test "undoes a block" do
      local = create_local_identity("undo_block_target")
      remote = create_remote_identity("https://remote.example/users/rosa", "rosa_remote")

      {:ok, _block} = Social.block(remote.id, local.id)
      assert Social.blocked?(remote.id, local.id)

      activity = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "https://remote.example/activities/undo-4",
        "type" => "Undo",
        "actor" => remote.ap_actor_url,
        "object" => %{
          "type" => "Block",
          "id" => "https://remote.example/activities/block-orig",
          "actor" => remote.ap_actor_url,
          "object" => "#{base_url()}/actors/#{local.id}"
        }
      }

      assert {:ok, :unblocked} = Inbox.process(activity)
      refute Social.blocked?(remote.id, local.id)
    end
  end

  describe "process/1 - invalid" do
    test "returns error for unsupported activity type" do
      # Validation runs before dispatch and rejects activities missing required
      # common fields (id, etc.), so we don't reach the unknown-type handler.
      assert {:error, {:validation_failed, _}} =
               Inbox.process(%{"type" => "Dislike", "actor" => "https://example.com/u/test"})
    end

    test "returns error for invalid activity" do
      assert {:error, :invalid_activity} = Inbox.process(%{})
    end
  end
end
