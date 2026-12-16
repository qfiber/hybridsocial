defmodule HybridsocialWeb.Plugs.ParseBody do
  @moduledoc """
  `Plug.Parsers`, with room for a file only when the sender is signed in.

  Bodies are read before the router runs, so without this anyone could make the
  server take in 100 MB on any route. Others may still send small multipart
  forms: some apps ask for their OAuth token that way.
  """
  alias HybridsocialWeb.Plugs.Auth

  @upload_bytes 100_000_000
  @body_bytes 1_000_000

  def init(opts), do: {parser(opts, @upload_bytes), parser(opts, @body_bytes)}

  def call(conn, {upload, small}) do
    # Only asked, not kept: the router decides which routes have a signed-in user.
    parser = if multipart?(conn) and signed_in?(conn), do: upload, else: small
    Plug.Parsers.call(conn, parser)
  end

  defp parser(opts, multipart_bytes) do
    Plug.Parsers.init(
      [parsers: [:urlencoded, {:multipart, length: multipart_bytes}, :json], length: @body_bytes] ++
        opts
    )
  end

  defp multipart?(conn) do
    case Plug.Conn.get_req_header(conn, "content-type") do
      [type | _] -> type |> String.downcase() |> String.starts_with?("multipart/")
      [] -> false
    end
  end

  defp signed_in?(conn), do: Auth.call(conn, []).assigns[:current_identity] != nil
end
