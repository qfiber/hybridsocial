defmodule HybridsocialWeb.Plugs.ClientIp do
  @moduledoc """
  Sets `conn.remote_ip` to the visitor's address instead of the proxy's.

  Headers are only believed when the connection comes from a private address,
  which is where our own proxy sits. Caddy sets `X-Client-IP` (it knows the
  Cloudflare ranges) and overwrites whatever the visitor sent. Behind another
  proxy the last `X-Forwarded-For` entry is used: it is the one the proxy added,
  while the ones before it are the visitor's own claim.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    peer = unmap(conn.remote_ip)
    %{conn | remote_ip: if(proxy?(peer), do: claimed_ip(conn) || peer, else: peer)}
  end

  defp claimed_ip(conn) do
    forwarded = conn |> get_req_header("x-forwarded-for") |> Enum.join(",") |> String.split(",")

    Enum.find_value([List.first(get_req_header(conn, "x-client-ip")), List.last(forwarded)], fn
      nil ->
        nil

      value ->
        case value |> String.trim() |> String.to_charlist() |> :inet.parse_strict_address() do
          {:ok, ip} -> unmap(ip)
          _ -> nil
        end
    end)
  end

  # A dual-stack socket reports IPv4 peers as ::ffff:a.b.c.d.
  defp unmap({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: {div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)}

  defp unmap(ip), do: ip

  defp proxy?({127, _, _, _}), do: true
  defp proxy?({10, _, _, _}), do: true
  defp proxy?({172, b, _, _}) when b in 16..31, do: true
  defp proxy?({192, 168, _, _}), do: true
  defp proxy?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp proxy?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF, do: true
  defp proxy?(_), do: false
end
