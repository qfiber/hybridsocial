defmodule HybridsocialWeb.Plugs.ClientIpTest do
  use ExUnit.Case, async: true

  alias HybridsocialWeb.Plugs.ClientIp

  defp ip(peer, headers) do
    conn = %{Plug.Test.conn(:get, "/") | remote_ip: peer, req_headers: headers}
    ClientIp.call(conn, []).remote_ip
  end

  test "believes the proxy's header, but not a visitor's" do
    headers = [{"x-client-ip", "203.0.113.7"}]
    assert ip({172, 18, 0, 5}, headers) == {203, 0, 113, 7}
    assert ip({0, 0, 0, 0, 0, 0xFFFF, 0xAC12, 0x0005}, headers) == {203, 0, 113, 7}
    assert ip({198, 51, 100, 1}, headers) == {198, 51, 100, 1}
  end

  test "without it, takes the entry the proxy added, not the one the visitor wrote" do
    assert ip({127, 0, 0, 1}, [{"x-forwarded-for", "1.1.1.1, 203.0.113.7"}]) == {203, 0, 113, 7}
    assert ip({127, 0, 0, 1}, [{"x-forwarded-for", "nonsense"}]) == {127, 0, 0, 1}
    assert ip({127, 0, 0, 1}, []) == {127, 0, 0, 1}
  end
end
