defmodule HybridsocialWeb.Plugs.ParseBodyTest do
  use HybridsocialWeb.ConnCase, async: true

  # A real body through the whole endpoint, as the test helpers skip the parser.
  defp upload(headers, bytes) do
    body =
      "--b\r\ncontent-disposition: form-data; name=\"note\"; filename=\"a.txt\"\r\n" <>
        "content-type: text/plain\r\n\r\n" <> String.duplicate("a", bytes) <> "\r\n--b--\r\n"

    conn = Plug.Test.conn(:post, "/api/v1/media", body)
    headers = [{"content-type", "multipart/form-data; boundary=b"} | headers]

    headers
    |> Enum.reduce(conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    |> HybridsocialWeb.Endpoint.call([])
  end

  test "only a signed-in sender may send a large body" do
    auth = auth_conn(build_conn(), create_user("bigupload", "bigupload@test.com"))
    bearer = Enum.filter(auth.req_headers, &(elem(&1, 0) == "authorization"))

    assert_raise Plug.Parsers.RequestTooLargeError, fn -> upload([], 2_000_000) end

    assert_raise Plug.Parsers.RequestTooLargeError, fn ->
      upload([{"authorization", "Bearer made-up"}], 2_000_000)
    end

    # Read whole, then turned down for lacking the `file` field.
    assert upload(bearer, 2_000_000).status == 400
    assert upload([], 1_000).status == 401
  end
end
