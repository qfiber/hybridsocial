defmodule Hybridsocial.NotificationsTest do
  use Hybridsocial.DataCase, async: false

  alias Hybridsocial.Notifications
  alias Hybridsocial.Notifications.Notification

  # ---------------------------------------------------------------------------
  # create_notification/1
  # ---------------------------------------------------------------------------

  describe "the in-app preference" do
    setup do
      recipient = create_user("inapp_recipient", "inapp_recipient@example.com")
      actor = create_user("inapp_actor", "inapp_actor@example.com")
      Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "user:#{recipient.id}")
      %{recipient: recipient, actor: actor}
    end

    defp notify(recipient, actor) do
      Notifications.create_notification(%{
        recipient_id: recipient.id,
        actor_id: actor.id,
        type: "follow"
      })
    end

    test "by default a notification goes out live", %{recipient: recipient, actor: actor} do
      assert {:ok, _} = notify(recipient, actor)
      assert_receive %{event: "notification"}
    end

    test "turned off, nothing goes out live, so nothing rings", %{
      recipient: recipient,
      actor: actor
    } do
      {:ok, _} = Notifications.update_preference(recipient.id, "follow", %{in_app: false})

      assert {:ok, %{id: _}} = notify(recipient, actor)
      refute_receive %{event: "notification"}, 100
    end

    test "turning off one type leaves the others live", %{recipient: recipient, actor: actor} do
      {:ok, _} = Notifications.update_preference(recipient.id, "reaction", %{in_app: false})

      assert {:ok, _} = notify(recipient, actor)
      assert_receive %{event: "notification"}
    end
  end

  describe "a reply that mentions the person it answers" do
    test "is one notification, pointing at the reply; others mentioned get theirs" do
      [author, replier, other] = for n <- ~w(author replier other), do: create_user("rm_#{n}")
      {:ok, post} = Hybridsocial.Social.Posts.create_post(author.id, %{"content" => "Hello"})

      {:ok, reply} =
        Hybridsocial.Social.Posts.create_post(replier.id, %{
          "content" => "@rm_author @rm_other hi",
          "parent_id" => post.id
        })

      kinds = fn id ->
        id |> Notifications.list_notifications() |> Enum.map(&{&1.type, &1.target_id})
      end

      assert kinds.(author.id) == [{"reply", reply.id}]
      assert kinds.(other.id) == [{"mention", reply.id}]
    end
  end

  describe "clean-up" do
    test "nothing is stored for accounts on other servers" do
      [remote, actor] = for n <- ~w(remote actor), do: create_user("clean_#{n}")
      remote |> Ecto.Changeset.change(is_local: false) |> Repo.update!()

      assert notify(remote, actor) == {:ok, :skipped}
      assert Repo.aggregate(Notification, :count) == 0
    end

    test "prune_read/1 deletes only old read ones" do
      [recipient, actor] = for n <- ~w(recipient actor), do: create_user("clean_#{n}")

      add = fn read, days ->
        Repo.insert!(%Notification{
          recipient_id: recipient.id,
          actor_id: actor.id,
          type: "follow",
          read: read,
          inserted_at: DateTime.add(DateTime.utc_now(), -days, :day)
        })
      end

      add.(true, 181)
      kept = [add.(true, 179), add.(false, 400)]

      assert Notifications.prune_read(180) == 1

      assert Notification |> Repo.all() |> Enum.map(& &1.id) |> Enum.sort() ==
               kept |> Enum.map(& &1.id) |> Enum.sort()
    end
  end

  describe "create_notification/1" do
    test "creates a notification with valid attrs" do
      alice = create_user("notif_alice1", "notif_alice1@example.com")
      bob = create_user("notif_bob1", "notif_bob1@example.com")

      assert {:ok, notification} =
               Notifications.create_notification(%{
                 recipient_id: alice.id,
                 actor_id: bob.id,
                 type: "follow"
               })

      assert notification.recipient_id == alice.id
      assert notification.actor_id == bob.id
      assert notification.type == "follow"
      assert notification.read == false
    end

    test "skips notification when actor == recipient" do
      alice = create_user("notif_alice2", "notif_alice2@example.com")

      assert {:ok, :skipped} =
               Notifications.create_notification(%{
                 recipient_id: alice.id,
                 actor_id: alice.id,
                 type: "follow"
               })
    end

    test "skips notification when recipient has muted the actor" do
      alice = create_user("notif_alice3", "notif_alice3@example.com")
      bob = create_user("notif_bob3", "notif_bob3@example.com")

      {:ok, _mute} = Hybridsocial.Social.mute(alice.id, bob.id)

      assert {:ok, :skipped} =
               Notifications.create_notification(%{
                 recipient_id: alice.id,
                 actor_id: bob.id,
                 type: "follow"
               })
    end

    test "a muted moderator's decisions still reach the recipient" do
      alice = create_user("notif_alice3m", "notif_alice3m@example.com")
      mod = create_user("notif_mod3m", "notif_mod3m@example.com")
      {:ok, _mute} = Hybridsocial.Social.mute(alice.id, mod.id)

      for type <- ~w(moderation_takedown moderation_sensitive appeal_approved appeal_rejected) do
        assert {:ok, %{type: ^type}} =
                 Notifications.create_notification(%{
                   recipient_id: alice.id,
                   actor_id: mod.id,
                   type: type
                 })
      end
    end

    test "creates notification with target_type and target_id" do
      alice = create_user("notif_alice4", "notif_alice4@example.com")
      bob = create_user("notif_bob4", "notif_bob4@example.com")
      post_id = Ecto.UUID.generate()

      assert {:ok, notification} =
               Notifications.create_notification(%{
                 recipient_id: alice.id,
                 actor_id: bob.id,
                 type: "reaction",
                 target_type: "post",
                 target_id: post_id
               })

      assert notification.target_type == "post"
      assert notification.target_id == post_id
    end
  end

  # ---------------------------------------------------------------------------
  # list_notifications/2
  # ---------------------------------------------------------------------------

  describe "list_notifications/2" do
    test "returns notifications for the given identity" do
      alice = create_user("notif_alice5", "notif_alice5@example.com")
      bob = create_user("notif_bob5", "notif_bob5@example.com")

      {:ok, _} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })

      notifications = Notifications.list_notifications(alice.id)
      assert length(notifications) == 1
      assert hd(notifications).type == "follow"
    end

    test "filters by types" do
      alice = create_user("notif_alice6", "notif_alice6@example.com")
      bob = create_user("notif_bob6", "notif_bob6@example.com")

      {:ok, _} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })

      {:ok, _} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "reaction",
          target_type: "post",
          target_id: Ecto.UUID.generate()
        })

      notifications = Notifications.list_notifications(alice.id, types: ["follow"])
      assert length(notifications) == 1
      assert hd(notifications).type == "follow"
    end

    test "filters by exclude_types" do
      alice = create_user("notif_alice7", "notif_alice7@example.com")
      bob = create_user("notif_bob7", "notif_bob7@example.com")

      {:ok, _} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })

      {:ok, _} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "reaction",
          target_type: "post",
          target_id: Ecto.UUID.generate()
        })

      notifications = Notifications.list_notifications(alice.id, exclude_types: ["follow"])
      assert length(notifications) == 1
      assert hd(notifications).type == "reaction"
    end

    test "respects limit" do
      alice = create_user("notif_alice8", "notif_alice8@example.com")
      bob = create_user("notif_bob8", "notif_bob8@example.com")

      for _ <- 1..5 do
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })
      end

      notifications = Notifications.list_notifications(alice.id, limit: 3)
      assert length(notifications) == 3
    end
  end

  # ---------------------------------------------------------------------------
  # get_notification/2
  # ---------------------------------------------------------------------------

  describe "get_notification/2" do
    test "returns the notification if owned by identity" do
      alice = create_user("notif_alice9", "notif_alice9@example.com")
      bob = create_user("notif_bob9", "notif_bob9@example.com")

      {:ok, created} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })

      notification = Notifications.get_notification(created.id, alice.id)
      assert notification.id == created.id
    end

    test "returns nil if not owned by identity" do
      alice = create_user("notif_alice10", "notif_alice10@example.com")
      bob = create_user("notif_bob10", "notif_bob10@example.com")

      {:ok, created} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })

      assert is_nil(Notifications.get_notification(created.id, bob.id))
    end
  end

  # ---------------------------------------------------------------------------
  # mark_read/2, mark_all_read/1
  # ---------------------------------------------------------------------------

  describe "mark_read/2" do
    test "marks a notification as read" do
      alice = create_user("notif_alice11", "notif_alice11@example.com")
      bob = create_user("notif_bob11", "notif_bob11@example.com")

      {:ok, created} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })

      assert {:ok, updated} = Notifications.mark_read(created.id, alice.id)
      assert updated.read == true
    end

    test "returns error if notification not found" do
      alice = create_user("notif_alice12", "notif_alice12@example.com")
      assert {:error, :not_found} = Notifications.mark_read(Ecto.UUID.generate(), alice.id)
    end
  end

  describe "mark_all_read/1" do
    test "marks all notifications as read for the identity" do
      alice = create_user("notif_alice13", "notif_alice13@example.com")
      bob = create_user("notif_bob13", "notif_bob13@example.com")

      for _ <- 1..3 do
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })
      end

      assert Notifications.unread_count(alice.id) == 3
      :ok = Notifications.mark_all_read(alice.id)
      assert Notifications.unread_count(alice.id) == 0
    end
  end

  # ---------------------------------------------------------------------------
  # unread_count/1
  # ---------------------------------------------------------------------------

  describe "unread_count/1" do
    test "counts unread notifications" do
      alice = create_user("notif_alice14", "notif_alice14@example.com")
      bob = create_user("notif_bob14", "notif_bob14@example.com")

      {:ok, n1} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })

      {:ok, _} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "reaction",
          target_type: "post",
          target_id: Ecto.UUID.generate()
        })

      assert Notifications.unread_count(alice.id) == 2

      Notifications.mark_read(n1.id, alice.id)
      assert Notifications.unread_count(alice.id) == 1
    end
  end

  # ---------------------------------------------------------------------------
  # dismiss_notification/2
  # ---------------------------------------------------------------------------

  describe "dismiss_notification/2" do
    test "deletes the notification" do
      alice = create_user("notif_alice15", "notif_alice15@example.com")
      bob = create_user("notif_bob15", "notif_bob15@example.com")

      {:ok, created} =
        Notifications.create_notification(%{
          recipient_id: alice.id,
          actor_id: bob.id,
          type: "follow"
        })

      assert {:ok, _} = Notifications.dismiss_notification(created.id, alice.id)
      assert is_nil(Notifications.get_notification(created.id, alice.id))
    end

    test "returns error if not found" do
      alice = create_user("notif_alice16", "notif_alice16@example.com")

      assert {:error, :not_found} =
               Notifications.dismiss_notification(Ecto.UUID.generate(), alice.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Preferences
  # ---------------------------------------------------------------------------

  describe "get_preferences/1" do
    test "returns empty map when no preferences set" do
      alice = create_user("notif_alice17", "notif_alice17@example.com")
      assert Notifications.get_preferences(alice.id) == %{}
    end

    test "returns preferences as map" do
      alice = create_user("notif_alice18", "notif_alice18@example.com")

      {:ok, _} =
        Notifications.update_preference(alice.id, "follow", %{"email" => true, "push" => false})

      prefs = Notifications.get_preferences(alice.id)
      assert prefs["follow"].email == true
      assert prefs["follow"].push == false
      assert prefs["follow"].in_app == true
    end
  end

  # #319: staff alert types were rejected by validation, so staff could
  # neither silence report emails (on by default) nor opt in to the rest.
  describe "staff email alert preferences" do
    test "staff see their alerts with the defaults filled in" do
      admin = create_admin("staffprefs1")
      prefs = Notifications.get_preferences(admin.id)

      assert prefs["admin_new_report"].email == true
      assert prefs["admin_pending_account"].email == false
      assert prefs["moderation_queue"].email == false
    end

    test "staff can turn a default-on alert off and a default-off alert on" do
      admin = create_admin("staffprefs2")

      assert {:ok, _} =
               Notifications.update_preference(admin.id, "admin_new_report", %{"email" => false})

      assert {:ok, _} =
               Notifications.update_preference(admin.id, "admin_pending_account", %{
                 "email" => true
               })

      refute Notifications.email_enabled?(admin.id, "admin_new_report", true)
      assert Notifications.email_enabled?(admin.id, "admin_pending_account", false)
    end

    test "members can't store staff alert types and don't see them" do
      member = create_user("staffprefs3")

      assert {:error, :forbidden} =
               Notifications.update_preference(member.id, "admin_new_report", %{"email" => true})

      refute Map.has_key?(Notifications.get_preferences(member.id), "admin_new_report")
    end

    test "the endpoint answers 403 to a member", %{} do
      member = create_user("staffprefs4")

      Phoenix.ConnTest.build_conn()
      |> auth_conn(member)
      |> Phoenix.ConnTest.dispatch(
        HybridsocialWeb.Endpoint,
        :patch,
        "/api/v1/notification_preferences",
        %{
          "type" => "admin_pending_account",
          "email" => true
        }
      )
      |> Phoenix.ConnTest.json_response(403)
    end
  end

  describe "update_preference/3" do
    test "creates a preference if it does not exist" do
      alice = create_user("notif_alice19", "notif_alice19@example.com")

      assert {:ok, pref} = Notifications.update_preference(alice.id, "follow", %{"email" => true})
      assert pref.type == "follow"
      assert pref.email == true
    end

    test "updates an existing preference" do
      alice = create_user("notif_alice20", "notif_alice20@example.com")

      {:ok, _} = Notifications.update_preference(alice.id, "follow", %{"email" => true})
      {:ok, pref} = Notifications.update_preference(alice.id, "follow", %{"email" => false})
      assert pref.email == false
    end
  end

  describe "should_notify?/3" do
    test "returns default values when no preference set" do
      alice = create_user("notif_alice21", "notif_alice21@example.com")

      assert Notifications.should_notify?(alice.id, "follow", :push) == true
      assert Notifications.should_notify?(alice.id, "follow", :in_app) == true
      assert Notifications.should_notify?(alice.id, "follow", :email) == false
    end

    test "returns preference values when set" do
      alice = create_user("notif_alice22", "notif_alice22@example.com")

      {:ok, _} =
        Notifications.update_preference(alice.id, "follow", %{"email" => true, "push" => false})

      assert Notifications.should_notify?(alice.id, "follow", :email) == true
      assert Notifications.should_notify?(alice.id, "follow", :push) == false
      assert Notifications.should_notify?(alice.id, "follow", :in_app) == true
    end
  end

  # ---------------------------------------------------------------------------
  # Convenience functions
  # ---------------------------------------------------------------------------

  describe "notify_follow/2" do
    test "creates a follow notification" do
      alice = create_user("notif_alice23", "notif_alice23@example.com")
      bob = create_user("notif_bob23", "notif_bob23@example.com")

      assert {:ok, notification} = Notifications.notify_follow(bob.id, alice.id)
      assert notification.type == "follow"
      assert notification.recipient_id == alice.id
      assert notification.actor_id == bob.id
    end
  end
end
