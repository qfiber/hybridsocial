defmodule Hybridsocial.AccountsTest do
  use Hybridsocial.DataCase, async: true

  alias Hybridsocial.Accounts

  @valid_user_attrs %{
    "handle" => "testuser",
    "display_name" => "Test User",
    "email" => "test@example.com",
    "password" => "password1234567890",
    "password_confirmation" => "password1234567890"
  }

  describe "register_user/1" do
    test "creates identity and user with valid data" do
      assert {:ok, identity} = Accounts.register_user(@valid_user_attrs)
      assert identity.handle == "testuser"
      assert identity.type == "user"
      assert identity.display_name == "Test User"
      assert identity.user.email == "test@example.com"
      assert identity.user.password_hash != nil
      assert identity.user.confirmation_token != nil
      assert identity.public_key != nil
      assert identity.private_key != nil
      assert identity.ap_actor_url != nil
    end

    test "rejects duplicate handle" do
      assert {:ok, _} = Accounts.register_user(@valid_user_attrs)

      assert {:error, changeset} =
               Accounts.register_user(%{@valid_user_attrs | "email" => "other@example.com"})

      assert %{handle: ["has already been taken"]} = errors_on(changeset)
    end

    test "rejects duplicate email" do
      assert {:ok, _} = Accounts.register_user(@valid_user_attrs)

      assert {:error, {:email_taken, %{handle: "other"}}} =
               Accounts.register_user(%{@valid_user_attrs | "handle" => "other"})

      refute Accounts.get_identity_by_handle("other")
    end

    test "rejects invalid handle characters" do
      attrs = %{@valid_user_attrs | "handle" => "bad handle!"}
      assert {:error, changeset} = Accounts.register_user(attrs)
      assert %{handle: [_]} = errors_on(changeset)
    end

    test "rejects short password" do
      attrs = %{@valid_user_attrs | "password" => "short", "password_confirmation" => "short"}
      assert {:error, changeset} = Accounts.register_user(attrs)
      assert %{password: [_]} = errors_on(changeset)
    end

    test "rejects mismatched password confirmation" do
      attrs = %{@valid_user_attrs | "password_confirmation" => "different"}
      assert {:error, changeset} = Accounts.register_user(attrs)
      assert %{password_confirmation: [_]} = errors_on(changeset)
    end
  end

  describe "authenticate_user/2" do
    setup do
      {:ok, identity} = Accounts.register_user(@valid_user_attrs)

      # Confirm the email so the confirmation gate doesn't mask the
      # credential-check results these tests assert on.
      Hybridsocial.Accounts.User
      |> Hybridsocial.Repo.get_by(identity_id: identity.id)
      |> Hybridsocial.Accounts.User.confirm_changeset()
      |> Hybridsocial.Repo.update!()

      %{identity: identity}
    end

    test "succeeds with correct credentials" do
      assert {:ok, user} = Accounts.authenticate_user("test@example.com", "password1234567890")
      assert user.email == "test@example.com"
    end

    test "succeeds with handle (username) instead of email" do
      assert {:ok, user} = Accounts.authenticate_user("testuser", "password1234567890")
      assert user.email == "test@example.com"
    end

    test "fails with handle + wrong password" do
      assert {:error, :invalid_credentials} =
               Accounts.authenticate_user("testuser", "wrong")
    end

    test "fails with non-existent handle" do
      assert {:error, :invalid_credentials} =
               Accounts.authenticate_user("nobody", "password1234567890")
    end

    test "fails with wrong password" do
      assert {:error, :invalid_credentials} =
               Accounts.authenticate_user("test@example.com", "wrong")
    end

    test "fails with non-existent email" do
      assert {:error, :invalid_credentials} =
               Accounts.authenticate_user("nonexistent@example.com", "password1234567890")
    end

    test "fails for suspended account", %{identity: identity} do
      {:ok, _} =
        identity
        |> Hybridsocial.Accounts.Identity.suspend_changeset()
        |> Hybridsocial.Repo.update()

      assert {:error, :account_suspended} =
               Accounts.authenticate_user("test@example.com", "password1234567890")
    end
  end

  describe "confirm_user/1" do
    test "confirms with valid token" do
      {:ok, identity} = Accounts.register_user(@valid_user_attrs)
      # The plaintext token is stored in the virtual field; the DB has the hash
      token = identity.user.confirmation_token_plaintext

      assert {:ok, user} = Accounts.confirm_user(token)
      assert user.confirmed_at != nil
      assert user.confirmation_token == nil
    end

    test "fails with invalid token" do
      assert {:error, :invalid_token} = Accounts.confirm_user("bogus_token")
    end

    test "stored token is a hash, not plaintext" do
      {:ok, identity} = Accounts.register_user(@valid_user_attrs)
      plaintext = identity.user.confirmation_token_plaintext
      stored = identity.user.confirmation_token

      # The stored value should be a SHA-256 hex digest, not the plaintext
      assert stored != plaintext
      expected_hash = :crypto.hash(:sha256, plaintext) |> Base.encode16(case: :lower)
      assert stored == expected_hash
    end
  end

  describe "get_identity/1" do
    test "returns identity by id" do
      {:ok, identity} = Accounts.register_user(@valid_user_attrs)
      assert found = Accounts.get_identity(identity.id)
      assert found.id == identity.id
    end

    test "returns nil for soft-deleted identity" do
      {:ok, identity} = Accounts.register_user(@valid_user_attrs)
      {:ok, _} = Accounts.soft_delete_identity(identity)
      assert Accounts.get_identity(identity.id) == nil
    end
  end

  describe "update_identity/2" do
    test "updates profile fields" do
      {:ok, identity} = Accounts.register_user(@valid_user_attrs)

      assert {:ok, updated} =
               Accounts.update_identity(identity, %{
                 "display_name" => "New Name",
                 "bio" => "Hello world"
               })

      assert updated.display_name == "New Name"
      assert updated.bio == "Hello world"
    end
  end

  describe "change_handle/2" do
    test "changes handle and reserves old one" do
      {:ok, identity} = Accounts.register_user(@valid_user_attrs)

      assert {:ok, %{identity: updated}} = Accounts.change_handle(identity, "newhandle")
      assert updated.handle == "newhandle"
      assert Accounts.handle_reserved?("testuser") == true
    end
  end

  describe "list_trending_accounts/1" do
    test "ranks personal accounts by recent engagement + followers, above quiet ones" do
      hot = create_user("tr_hot")
      pop = create_user("tr_pop")
      cold = create_user("tr_cold")

      post =
        %Hybridsocial.Social.Post{}
        |> Hybridsocial.Social.Post.create_changeset(%{
          identity_id: hot.id,
          content: "engaged",
          visibility: "public"
        })
        |> Repo.insert!()

      post |> Ecto.Changeset.change(reaction_count: 40) |> Repo.update!()

      for i <- 1..6 do
        f = create_user("tr_f#{i}")

        Repo.insert!(%Hybridsocial.Social.Follow{
          follower_id: f.id,
          followee_id: pop.id,
          status: :accepted
        })
      end

      ranked = Accounts.list_trending_accounts() |> Enum.map(& &1.id)

      assert hot.id in ranked
      assert pop.id in ranked
      assert cold.id in ranked

      cold_idx = Enum.find_index(ranked, &(&1 == cold.id))
      # Both the engaged author and the well-followed account outrank the quiet one.
      assert Enum.find_index(ranked, &(&1 == hot.id)) < cold_idx
      assert Enum.find_index(ranked, &(&1 == pop.id)) < cold_idx
    end

    # This list is public, so only public engagement may feed it. Otherwise a
    # burst of reactions inside a private group — or on a DM-visibility post —
    # silently promotes its author to the top of Explore for everyone.
    #
    # Discriminating setup: a barely-engaged PUBLIC post (1 reaction) against a
    # hugely-engaged NON-PUBLIC one (500). Scores differ either way, so the
    # recency tiebreak can't mask the result. If non-public engagement counted,
    # 500 would beat 1 and the private author would rank first.
    for {handle, visibility} <- [
          {"foll", "followers"},
          {"grp", "group"},
          {"list", "list"},
          {"dm", "direct"},
          {"unl", "unlisted"}
        ] do
      test "engagement on a #{visibility} post does not count toward the ranking" do
        visibility = unquote(visibility)

        public_small = create_user("tr_vis_pub_#{unquote(handle)}")
        add_post(public_small, "public", 1)

        private_huge = create_user("tr_vis_priv_#{unquote(handle)}")
        add_post(private_huge, visibility, 500)

        ranked = Accounts.list_trending_accounts() |> Enum.map(& &1.id)
        pub_idx = Enum.find_index(ranked, &(&1 == public_small.id))
        priv_idx = Enum.find_index(ranked, &(&1 == private_huge.id))

        assert pub_idx < priv_idx,
               "a #{visibility} post's 500 reactions outranked a public post's 1 — " <>
                 "non-public engagement is leaking into a public ranking"
      end
    end

    test "a silenced account is excluded" do
      silenced = create_user("tr_silenced")
      add_post(silenced, "public", 500)

      assert silenced.id in (Accounts.list_trending_accounts() |> Enum.map(& &1.id))

      silenced |> Ecto.Changeset.change(is_silenced: true) |> Repo.update!()

      # Silencing exists to cut public reach; topping Explore is the opposite.
      refute silenced.id in (Accounts.list_trending_accounts() |> Enum.map(& &1.id))
    end

    test "a suspended account is excluded" do
      suspended = create_user("tr_suspended")
      assert suspended.id in (Accounts.list_trending_accounts() |> Enum.map(& &1.id))

      suspended |> Ecto.Changeset.change(is_suspended: true) |> Repo.update!()
      refute suspended.id in (Accounts.list_trending_accounts() |> Enum.map(& &1.id))
    end

    defp add_post(author, visibility, reactions) do
      %Hybridsocial.Social.Post{}
      |> Hybridsocial.Social.Post.create_changeset(%{
        identity_id: author.id,
        content: "post by #{author.handle}",
        visibility: visibility
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(reaction_count: reactions)
      |> Repo.update!()
    end
  end
end
