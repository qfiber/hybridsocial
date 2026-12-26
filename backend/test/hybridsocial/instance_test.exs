defmodule Hybridsocial.InstanceTest do
  use Hybridsocial.DataCase, async: false

  import Ecto.Query

  alias Hybridsocial.Instance

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Hybridsocial.Repo, {:shared, self()})
    start_supervised!(Hybridsocial.Config.Store)
    :ok
  end

  test "info returns instance data" do
    info = Instance.info()
    assert info.title == "HybridSocial"
    assert info.version =~ "HybridSocial #{Hybridsocial.Instance.version()}"
    assert is_map(info.stats)
    assert is_integer(info.stats.user_count)
  end

  test "info can be sent as JSON when a contact account is set" do
    contact = create_user("contact", "contact@example.com")
    Hybridsocial.Config.set("contact_account_handle", "contact")

    assert %{"id" => id, "acct" => "contact"} =
             Instance.info() |> Jason.encode!() |> Jason.decode!() |> Map.get("contact_account")

    assert id == contact.id
  end

  test "nodeinfo returns 2.0 format" do
    ni = Instance.nodeinfo()
    assert ni.version == "2.0"
    assert ni.software.name == "hybridsocial"
    assert "activitypub" in ni.protocols
    assert is_integer(ni.usage.localPosts)
  end

  test "stats count this server's users and posts, not the remote ones it has seen" do
    local = create_user("stats_local", "stats_local@example.com")
    remote = create_user("stats_remote", "stats_remote@example.com")

    Hybridsocial.Repo.update_all(
      from(i in Hybridsocial.Accounts.Identity, where: i.id == ^remote.id),
      set: [is_local: false, ap_actor_url: "https://Remote.Example:443/users/stats_remote"]
    )

    before = fresh_stats()

    for identity <- [local, remote] do
      %Hybridsocial.Social.Post{}
      |> Hybridsocial.Social.Post.create_changeset(%{
        identity_id: identity.id,
        content: "hello",
        visibility: "public"
      })
      |> Hybridsocial.Repo.insert!()
    end

    # Counts are cached, so the new posts only show once the cache is cleared.
    assert Instance.stats() == before
    stats = fresh_stats()
    # Only the local post is counted.
    assert stats.status_count == before.status_count + 1

    # The remote account is not a user of this server, but its host is a peer.
    local_users =
      Hybridsocial.Repo.aggregate(
        from(i in Hybridsocial.Accounts.Identity,
          where: i.type == "user" and i.is_local == true and is_nil(i.deleted_at)
        ),
        :count
      )

    assert stats.user_count == local_users
    assert stats.domain_count >= 1
    assert Instance.nodeinfo().usage.users.total == local_users
  end

  test "user_agent/0 names the software, the real version and this instance" do
    ua = Hybridsocial.Instance.user_agent()

    assert ua ==
             "HybridSocial/#{Hybridsocial.Instance.version()} (+#{HybridsocialWeb.Endpoint.url()})"

    assert Hybridsocial.Instance.user_agent("MediaProxy") =~ ~r{^HybridSocial MediaProxy/}
    # Other HybridSocial instances detect previews by the "hybridsocial" substring.
    assert String.downcase(Hybridsocial.Instance.user_agent("LinkPreview")) =~ "hybridsocial"
  end

  defp fresh_stats do
    for key <- ~w(user_count post_count domain_count) do
      Hybridsocial.Cache.delete("instance:" <> key)
    end

    Instance.stats()
  end
end
