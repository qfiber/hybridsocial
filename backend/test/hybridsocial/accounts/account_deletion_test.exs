defmodule Hybridsocial.Accounts.AccountDeletionTest do
  use Hybridsocial.DataCase, async: false

  import Hybridsocial.AccountsFixtures

  alias Hybridsocial.Accounts
  alias Hybridsocial.Accounts.{AccountDeletion, AccountErasureWorker, Identity, User}
  alias Hybridsocial.Repo
  alias Hybridsocial.Social.{Post, Posts}
  alias Hybridsocial.Media.{MediaFile, Storage}
  alias Hybridsocial.Messaging
  alias Hybridsocial.Messaging.{Conversation, Message}
  alias HybridsocialWeb.Helpers.Account, as: AccountHelper

  defp media_fixture(identity_id, attrs \\ %{}) do
    %MediaFile{}
    |> MediaFile.create_changeset(
      Map.merge(
        %{
          "identity_id" => identity_id,
          "content_type" => "image/jpeg",
          "file_size" => 123,
          "storage_path" => "test/#{Ecto.UUID.generate()}.jpg"
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  describe "delete_account/1" do
    test "hard-deletes the account's posts and replies, keeps others'" do
      target = create_user("target_del")
      other = create_user("bystander_del")

      {:ok, post} = Hybridsocial.Social.Posts.create_post(target.id, %{"content" => "mine"})

      {:ok, _reply} =
        Hybridsocial.Social.Posts.create_post(target.id, %{"content" => "also mine"})

      {:ok, kept} = Hybridsocial.Social.Posts.create_post(other.id, %{"content" => "not mine"})

      assert {:ok, summary} = AccountDeletion.delete_account(target)
      assert summary.posts_deleted == 2

      assert Repo.get(Post, post.id) == nil
      refute Repo.get(Post, kept.id) == nil
    end

    test "deletes media owned by the account" do
      target = create_user("media_del")
      m = media_fixture(target.id)

      assert {:ok, summary} = AccountDeletion.delete_account(target)
      assert summary.media_deleted >= 1
      assert Repo.get(MediaFile, m.id) == nil
    end

    test "soft-deletes the identity and renders it as \"Deleted User\"" do
      target = create_user("soft_del")

      assert {:ok, _} = AccountDeletion.delete_account(target)

      # Ordinary lookup no longer finds it...
      assert Accounts.get_identity(target.id) == nil
      # ...but the row survives for DM history and renders scrubbed.
      reloaded = Accounts.get_identity_including_deleted(target.id)
      refute is_nil(reloaded.deleted_at)

      summary = AccountHelper.serialize_summary(reloaded)
      assert summary.display_name == "Deleted User"
      assert summary.handle == "deleted"
      assert summary.avatar_url == nil
    end

    test "keeps a DM when the other participant survives" do
      alice = create_trusted_user("dm_alice")
      bob = create_trusted_user("dm_bob")

      {:ok, conv} = Messaging.find_or_create_direct(alice.id, bob.id)
      {:ok, _msg} = Messaging.send_message(conv.id, alice.id, %{"content" => "hi bob"})

      assert {:ok, summary} = AccountDeletion.delete_account(alice)
      assert summary.conversations_dropped == 0

      # Conversation and its message are still there for Bob.
      refute Repo.get(Conversation, conv.id) == nil
      assert Repo.aggregate(from(m in Message, where: m.conversation_id == ^conv.id), :count) == 1
    end

    test "drops a DM once both participants are deleted" do
      alice = create_trusted_user("dead_alice")
      bob = create_trusted_user("dead_bob")

      {:ok, conv} = Messaging.find_or_create_direct(alice.id, bob.id)
      {:ok, _msg} = Messaging.send_message(conv.id, alice.id, %{"content" => "hi"})

      {:ok, _} = AccountDeletion.delete_account(alice)
      assert Repo.get(Conversation, conv.id) != nil

      assert {:ok, summary} = AccountDeletion.delete_account(bob)
      assert summary.conversations_dropped == 1
      assert Repo.get(Conversation, conv.id) == nil
      assert Repo.aggregate(from(m in Message, where: m.conversation_id == ^conv.id), :count) == 0
    end
  end

  describe "erase_expired/1" do
    defp delete_days_ago(identity, days) do
      {:ok, deleted} = Accounts.soft_delete_identity(identity)
      at = DateTime.add(DateTime.utc_now(), -days, :day)
      Repo.update_all(from(i in Identity, where: i.id == ^identity.id), set: [deleted_at: at])
      %{deleted | deleted_at: at}
    end

    test "erases an account 30 days after it was deleted, and no other" do
      old = create_trusted_user("erase_old", "erase_old@example.com")
      recent = create_user("erase_recent")
      alive = create_trusted_user("erase_alive")

      {:ok, mine} = Posts.create_post(old.id, %{"content" => "mine"})
      {:ok, theirs} = Posts.create_post(alive.id, %{"content" => "theirs"})
      {:ok, _} = Posts.react(theirs.id, old.id, "like")
      {:ok, _} = Posts.boost(theirs.id, old.id)
      assert %{reaction_count: 1, boost_count: 1} = Repo.get(Post, theirs.id)
      {:ok, _} = Hybridsocial.Social.follow(old.id, alive.id)
      media = media_fixture(old.id)
      {:ok, conv} = Messaging.find_or_create_direct(old.id, alive.id)
      {:ok, _} = Messaging.send_message(conv.id, old.id, %{"content" => "hi"})

      Repo.update_all(from(i in Identity, where: i.id == ^old.id),
        set: [display_name: "Old Name", bio: "about me", location: "Here"]
      )

      delete_days_ago(old, 31)
      delete_days_ago(recent, 29)

      assert [%{id: id}] = AccountDeletion.expired(30)
      assert id == old.id
      assert AccountDeletion.erase_expired(30) == 1

      refute Repo.get(User, old.id)
      refute Accounts.get_user_by_email("erase_old@example.com")
      refute Repo.get(Post, mine.id)
      refute Repo.get(MediaFile, media.id)
      assert %{reaction_count: 0, boost_count: 0} = Repo.get(Post, theirs.id)

      # The username stays taken, with nothing else on it.
      assert %{handle: "erase_old", display_name: nil, bio: nil, location: nil} =
               Repo.get(Identity, old.id)

      # The other side keeps the thread.
      assert Repo.aggregate(from(m in Message, where: m.conversation_id == ^conv.id), :count) == 1

      assert Repo.get(User, recent.id)
      assert Repo.get(User, alive.id)
      assert AccountDeletion.erase_expired(30) == 0
    end

    test "removes files from a migrated server, unless somebody else uses them" do
      old = create_user("erase_files")
      other = create_user("keeps_file")
      [mine, shared] = for c <- ["a", "b"], do: String.duplicate(c, 64) <> ".jpg"
      logo = "erase_test_logo.png"
      paths = Map.new([mine, shared, logo], &{&1, Path.join(Storage.uploads_dir(), &1)})
      File.mkdir_p!(Storage.uploads_dir())
      Enum.each(paths, fn {_, path} -> File.write!(path, "x") end)
      on_exit(fn -> Enum.each(paths, fn {_, path} -> File.rm(path) end) end)

      for {id, name} <- [{old.id, mine}, {old.id, shared}, {other.id, shared}] do
        media_fixture(id)
        |> Ecto.Changeset.change(storage_path: nil, remote_url: Storage.url(name))
        |> Repo.update!()
      end

      # Not theirs: an address that they typed as their picture.
      Repo.update_all(from(i in Identity, where: i.id == ^old.id),
        set: [avatar_url: Storage.url(logo)]
      )

      delete_days_ago(old, 31)
      assert AccountDeletion.erase_expired(30) == 1

      refute File.exists?(paths[mine])
      assert File.exists?(paths[shared])
      assert File.exists?(paths[logo])
    end

    test "refuses an account that isn't deleted" do
      user = create_user("erase_not")
      assert_raise FunctionClauseError, fn -> AccountDeletion.erase(user) end
    end

    test "every table that points at identities is erased or kept on purpose" do
      %{rows: rows} =
        Repo.query!(
          "SELECT DISTINCT conrelid::regclass::text FROM pg_constraint WHERE confrelid = 'identities'::regclass AND contype = 'f'"
        )

      known = AccountDeletion.personal_tables() ++ AccountDeletion.kept_tables()
      assert List.flatten(rows) -- known == []
    end
  end

  describe "AccountErasureWorker" do
    setup do
      start_supervised!(Hybridsocial.Config.Store)
      :ok
    end

    test "erases nothing when the setting is 0 or nonsense" do
      user = create_user("erase_off")
      delete_days_ago(user, 400)

      for value <- [0, "0", "", "-5", "abc", nil] do
        Hybridsocial.Config.set("deleted_account_retention_days", value)
        assert AccountErasureWorker.run_once() == 0
      end

      assert Repo.get(User, user.id)
      Hybridsocial.Config.set("deleted_account_retention_days", "30")
      assert AccountErasureWorker.run_once() == 1
    end
  end
end
