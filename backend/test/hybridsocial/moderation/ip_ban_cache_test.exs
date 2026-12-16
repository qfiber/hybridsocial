defmodule Hybridsocial.Moderation.IpBanCacheTest do
  # async: false, as the cached list is shared.
  use Hybridsocial.DataCase, async: false

  alias Hybridsocial.{Cache, Moderation}

  setup do
    Application.put_env(:hybridsocial, :cache_ip_bans, true)
    Cache.delete("ip_bans")

    on_exit(fn ->
      Application.put_env(:hybridsocial, :cache_ip_bans, false)
      Cache.delete("ip_bans")
    end)
  end

  test "a ban and its removal count at once, and an expired one doesn't" do
    refute Moderation.ip_banned?("203.0.113.7")

    {:ok, ban} = Moderation.create_ip_ban(%{ip_address: "203.0.113.0", subnet_mask: "24"})
    assert Moderation.ip_banned?("203.0.113.7")
    # The second answer comes from the cache.
    assert [%{"ip" => "203.0.113.0"}] = Cache.get("ip_bans")
    assert Moderation.ip_banned?("203.0.113.7")

    {:ok, _} = Moderation.delete_ip_ban(ban.id)
    refute Moderation.ip_banned?("203.0.113.7")

    past = DateTime.add(DateTime.utc_now(), -60)
    {:ok, _} = Moderation.create_ip_ban(%{ip_address: "203.0.113.7", expires_at: past})
    refute Moderation.ip_banned?("203.0.113.7")
  end
end
