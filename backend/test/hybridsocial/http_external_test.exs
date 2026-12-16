defmodule Hybridsocial.HTTPExternalTest do
  use ExUnit.Case, async: true

  alias Hybridsocial.HTTP

  @public "http://203.0.113.10/start"
  @opts [external: true, follow_redirect: true, plug: {Req.Test, __MODULE__}]

  defp redirect_to(location) do
    Req.Test.stub(__MODULE__, fn
      %{request_path: "/start"} = conn ->
        conn |> Plug.Conn.put_resp_header("location", location) |> Plug.Conn.send_resp(302, "")

      conn ->
        Plug.Conn.send_resp(conn, 200, "#{conn.host}#{conn.request_path}")
    end)
  end

  test "refuses internal addresses, and only for external requests" do
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 200, "internal"))

    for host <- ~w(127.0.0.1 10.1.2.3 169.254.169.254 localhost [::1]) do
      assert {:error, %HTTP.Error{}} = HTTP.get("http://#{host}/", [], @opts)
    end

    assert {:ok, %{body: "internal"}} =
             HTTP.get("http://127.0.0.1/", [], plug: {Req.Test, __MODULE__})
  end

  test "refuses a redirect to an internal address" do
    redirect_to("http://169.254.169.254/latest/meta-data")
    assert {:error, %HTTP.Error{reason: :private_ip}} = HTTP.get(@public, [], @opts)
  end

  test "follows a public redirect, building the headers again for each hop" do
    redirect_to("/next")
    test = self()

    headers = fn url ->
      send(test, {:signed, url})
      []
    end

    assert {:ok, %{status_code: 200, body: "203.0.113.10/next"}} =
             HTTP.get(@public, headers, @opts)

    assert_received {:signed, @public}
    assert_received {:signed, "http://203.0.113.10/next"}
  end

  test "stops a redirect loop, and returns the redirect when not following" do
    redirect_to("/start")
    assert {:error, %HTTP.Error{reason: :too_many_redirects}} = HTTP.get(@public, [], @opts)

    opts = Keyword.delete(@opts, :follow_redirect)
    assert {:ok, %{status_code: 302}} = HTTP.get(@public, [], opts)
  end

  test "pins http to the checked address but keeps the name" do
    assert {"http://203.0.113.7:8080/a?b=1", [{"Host", "remote.example:8080"}]} =
             HTTP.pin_address("http://remote.example:8080/a?b=1", {203, 0, 113, 7}, [])

    assert {"https://remote.example/a", []} =
             HTTP.pin_address("https://remote.example/a", {203, 0, 113, 7}, [])
  end

  test "gives up on a response that is too large" do
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 200, String.duplicate("a", 2_000)))

    assert {:ok, %{body: body}} = HTTP.get(@public, [], @opts)
    assert byte_size(body) == 2_000

    assert {:error, %HTTP.Error{reason: :body_too_large}} =
             HTTP.get(@public, [], [max_body_length: 1_000] ++ @opts)
  end
end
