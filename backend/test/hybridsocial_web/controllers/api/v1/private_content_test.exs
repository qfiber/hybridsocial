defmodule HybridsocialWeb.Api.V1.PrivateContentTest do
  # What people must not see, or do, outside their own posts, groups and chats.
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.{Groups, Messaging, Repo}
  alias Hybridsocial.Social.{Lists, Polls, Posts}

  setup %{conn: conn} do
    owner = create_user("pcowner")
    other = create_user("pcother")

    {:ok,
     owner: owner,
     other: other,
     as_owner: auth_conn(conn, owner),
     as_other: auth_conn(conn, other)}
  end

  defp private_group(owner, visibility \\ :private) do
    {:ok, group} =
      Groups.create_group(owner.id, %{
        "name" => "Quiet #{System.unique_integer([:positive])}",
        "visibility" => to_string(visibility)
      })

    group
  end

  defp join(group, identity) do
    {:ok, member} =
      %Groups.GroupMember{}
      |> Groups.GroupMember.changeset(%{
        group_id: group.id,
        identity_id: identity.id,
        role: :member,
        status: :approved
      })
      |> Repo.insert()

    member
  end

  test "a scheduled post stays hidden until it goes out", ctx do
    {:ok, post} = Posts.create_post(ctx.owner.id, %{"content" => "not yet"})
    later = DateTime.add(DateTime.utc_now(), 3600)

    post =
      post |> Ecto.Changeset.change(scheduled_at: later, published_at: nil) |> Repo.update!()

    path = "/api/v1/statuses/#{post.id}"
    assert ctx.conn |> get(path) |> json_response(404)
    assert ctx.as_other |> get(path) |> json_response(404)
    assert ctx.as_owner |> get(path) |> json_response(200)

    listed = ctx.as_other |> get("/api/v1/accounts/#{ctx.owner.id}/statuses") |> response(200)
    refute listed =~ post.id

    post |> Ecto.Changeset.change(published_at: DateTime.utc_now()) |> Repo.update!()
    assert ctx.conn |> get(path) |> json_response(200)
  end

  test "a private group's posts, name and members stay with its members", ctx do
    group = private_group(ctx.owner)

    {:ok, post} =
      Posts.create_post(ctx.owner.id, %{"content" => "inside", "group_id" => group.id})

    assert post.visibility == "group"
    assert ctx.as_other |> get("/api/v1/statuses/#{post.id}") |> json_response(404)
    assert ctx.as_other |> get("/api/v1/groups/#{group.id}/members") |> json_response(403)

    for path <- ["/api/v1/groups", "/api/v1/groups?q=Quiet"] do
      refute ctx.as_other |> get(path) |> response(200) =~ group.id
      assert ctx.as_owner |> get(path) |> response(200) =~ group.id
    end

    join(group, ctx.other)
    assert ctx.as_other |> get("/api/v1/statuses/#{post.id}") |> json_response(200)
    assert ctx.as_other |> get("/api/v1/groups/#{group.id}/members") |> json_response(200)
  end

  test "a banned member can't read, or leave and join again", ctx do
    group = private_group(ctx.owner)
    member = join(group, ctx.other)

    {:ok, post} =
      Posts.create_post(ctx.owner.id, %{"content" => "inside", "group_id" => group.id})

    {:ok, _} = Groups.ban_member(group.id, ctx.owner.id, member.id)

    assert ctx.as_other |> get("/api/v1/statuses/#{post.id}") |> json_response(404)

    refute post.id in (Hybridsocial.Social.Post
                       |> Hybridsocial.Feeds.Visibility.apply_post_visibility(ctx.other.id)
                       |> Repo.all()
                       |> Enum.map(& &1.id))

    assert {:error, :not_member} = Groups.leave_group(group.id, ctx.other.id)
    assert Groups.get_membership(group.id, ctx.other.id).status == :banned
  end

  test "only the owner opens a list", ctx do
    {:ok, list} = Lists.create_list(ctx.owner.id, "People I avoid")

    assert ctx.as_other |> get("/api/v1/lists/#{list.id}") |> json_response(404)
    assert ctx.as_owner |> get("/api/v1/lists/#{list.id}") |> json_response(200)
  end

  test "message reactions stay within the conversation", ctx do
    [friend, third] = for handle <- ["pcfriend", "pcthird"], do: create_user(handle)

    for %{id: id} <- [friend, third] do
      %Messaging.DmPreference{}
      |> Ecto.Changeset.change(identity_id: id, allow_group_dms: true)
      |> Repo.insert!()
    end

    make_trusted(ctx.owner)
    {:ok, chat} = Messaging.create_group_dm(ctx.owner.id, [friend.id, third.id])
    {:ok, message} = Messaging.send_message(chat.id, ctx.owner.id, %{"content" => "hi"})
    path = "/api/v1/conversations/#{chat.id}/messages/#{message.id}/reactions"

    assert ctx.as_other |> get(path) |> json_response(404)
    assert ctx.as_other |> post(path, %{"emoji" => "👍"}) |> json_response(404)
    assert ctx.as_owner |> get(path) |> json_response(200)

    # Declining takes only the person who declined out of it.
    Messaging.decline_conversation(chat.id, friend.id)
    assert Repo.get(Messaging.Conversation, chat.id)
    assert {:error, _} = Messaging.get_conversation(chat.id, friend.id)
  end

  test "a poll is as private as its post, and counts each person once", ctx do
    {:ok, post} =
      Posts.create_post(ctx.owner.id, %{"content" => "which?", "visibility" => "direct"})

    {:ok, poll} = Polls.create_poll(post.id, %{"options" => ["a", "b"]})
    poll = Polls.get_poll_by_id(poll.id)
    choices = Enum.map(poll.options, & &1.id)

    assert ctx.as_other |> get("/api/v1/polls/#{poll.id}") |> json_response(404)
    assert ctx.as_owner |> get("/api/v1/polls/#{poll.id}") |> json_response(200)

    vote = &post(&1, "/api/v1/polls/#{poll.id}/votes", %{"choices" => &2, "option_ids" => &2})
    assert ctx.as_other |> vote.([hd(choices)]) |> json_response(404)

    assert {:ok, _} = Polls.vote(poll.id, ctx.other.id, [hd(choices)])
    assert {:error, _} = Polls.vote(poll.id, ctx.other.id, [List.last(choices)])
    assert Polls.get_poll_by_id(poll.id).voters_count == 1
  end
end
