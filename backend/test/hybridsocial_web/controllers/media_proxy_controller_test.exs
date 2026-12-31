defmodule HybridsocialWeb.MediaProxyControllerTest do
  # async: false: runtime config (Config.Store), UPLOADS_DIR and the Req
  # stub seam are all global.
  use HybridsocialWeb.ConnCase, async: false

  alias Hybridsocial.Config
  alias Hybridsocial.Media.MediaProxy

  # A public address rather than a name, so the host check needs no DNS.
  @remote "https://203.0.113.10/files/cat.png"
  @body "PNG-LIKE-BYTES"

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Hybridsocial.Repo, {:shared, self()})
    start_supervised!(Hybridsocial.Config.Store)

    tmp =
      Path.join(System.tmp_dir!(), "hs_proxy_ctrl_test_#{:erlang.unique_integer([:positive])}")

    File.mkdir_p!(tmp)
    System.put_env("UPLOADS_DIR", tmp)

    Application.put_env(:hybridsocial, :media_proxy_req_options, plug: {Req.Test, __MODULE__})

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("image/png", nil)
      |> Plug.Conn.send_resp(200, @body)
    end)

    on_exit(fn ->
      Application.delete_env(:hybridsocial, :media_proxy_req_options)
      System.delete_env("UPLOADS_DIR")
      File.rm_rf!(tmp)
    end)

    # A failed fetch is remembered for a few seconds.
    Hybridsocial.Cache.flush_pattern("media_proxy:*")
    Config.set("media_proxy_enabled", true)
    {:ok, tmp_dir: tmp}
  end

  defp proxy_path, do: @remote |> MediaProxy.url() |> URI.parse() |> Map.get(:path)

  defp tmp_files(tmp_dir) do
    case File.ls(Path.join([tmp_dir, "proxy_cache", ".tmp"])) do
      {:ok, files} -> files
      {:error, _} -> []
    end
  end

  test "with the cache disabled, serves the media instead of crashing", %{
    conn: conn,
    tmp_dir: tmp
  } do
    Config.set("media_proxy_cache_enabled", false)

    conn = get(conn, proxy_path())

    assert response(conn, 200) == @body
    assert [content_type | _] = get_resp_header(conn, "content-type")
    assert content_type =~ "image/png"
    # The uncached download is cleaned up once it's sent.
    assert tmp_files(tmp) == []
  end

  test "fetches a file once for everyone who asks at the same time", %{conn: conn} do
    Config.set("media_proxy_cache_enabled", true)
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, :fetched)
      Process.sleep(150)

      conn
      |> Plug.Conn.put_resp_content_type("image/png", nil)
      |> Plug.Conn.send_resp(200, @body)
    end)

    bodies =
      1..4
      |> Enum.map(fn _ -> Task.async(fn -> conn |> get(proxy_path()) |> response(200) end) end)
      |> Task.await_many()

    assert bodies == List.duplicate(@body, 4)
    assert_received :fetched
    refute_received :fetched
  end

  test "with the cache disabled, honours Range requests", %{conn: conn} do
    Config.set("media_proxy_cache_enabled", false)

    conn = conn |> put_req_header("range", "bytes=0-2") |> get(proxy_path())

    assert response(conn, 206) == binary_part(@body, 0, 3)
  end

  test "sends a video in pieces when the range has no end", %{conn: conn} do
    Config.set("media_proxy_cache_enabled", true)
    piece = 1_048_576
    video = :binary.copy("v", piece + 10)

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_resp_content_type("video/mp4", nil) |> Plug.Conn.send_resp(200, video)
    end)

    ask = fn range -> conn |> put_req_header("range", range) |> get(proxy_path()) end

    first = ask.("bytes=0-")
    assert byte_size(response(first, 206)) == piece
    assert get_resp_header(first, "content-range") == ["bytes 0-#{piece - 1}/#{piece + 10}"]

    rest = ask.("bytes=#{piece}-")
    assert byte_size(response(rest, 206)) == 10
    assert get_resp_header(rest, "content-range") == ["bytes #{piece}-#{piece + 9}/#{piece + 10}"]

    # A range with an end is sent as asked.
    assert byte_size(response(ask.("bytes=0-#{piece + 5}"), 206)) == piece + 6
  end

  # #317: a client hanging up mid-transfer made the adapter raise after the
  # 206 headers went out, and Phoenix logged a second response, a 500.
  defmodule HangupAdapter do
    @moduledoc false
    # The stock test adapter, except the client is gone when the file is sent.
    for {name, arity} <- Plug.Adapters.Test.Conn.__info__(:functions), name != :send_file do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: Plug.Adapters.Test.Conn.unquote(name)(unquote_splicing(args))
    end

    def send_file(_state, _status, _headers, _path, _offset, _length) do
      raise Bandit.TransportError, message: "Unrecoverable error: closed", error: :closed
    end
  end

  test "a client hanging up mid-transfer ends the request without an error" do
    Config.set("media_proxy_cache_enabled", true)
    ["", "proxy", "media", signature, encoded] = String.split(proxy_path(), "/")
    params = %{"signature" => signature, "encoded_url" => encoded}

    conn =
      Plug.Test.conn(:get, proxy_path())
      |> put_req_header("range", "bytes=0-2")
      |> Map.update!(:adapter, fn {_, state} -> {HangupAdapter, state} end)
      |> Map.merge(%{params: params, path_params: params})
      |> HybridsocialWeb.MediaProxyController.call(:show)

    assert conn.state == :sent
    assert conn.status == 206
    assert conn.halted
  end

  test "with the cache enabled, serves and then hits the cache", %{conn: conn} do
    Config.set("media_proxy_cache_enabled", true)

    assert response(get(conn, proxy_path()), 200) == @body

    # Second request is served from disk: an upstream call would now fail.
    Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 500, "upstream down") end)
    assert response(get(build_conn(), proxy_path()), 200) == @body
  end

  describe "what it refuses to fetch" do
    setup do
      Config.set("media_proxy_cache_enabled", false)
      :ok
    end

    test "anything, when the proxy is off", %{conn: conn} do
      path = proxy_path()
      Config.set("media_proxy_enabled", false)
      assert json_response(get(conn, path), 404)
    end

    test "a URL signed with the key that used to be the default", %{conn: conn} do
      encoded = Base.url_encode64("http://127.0.0.1:9200/", padding: false)

      for data <- [encoded, "media_proxy:" <> encoded] do
        signature =
          :crypto.mac(:hmac, :sha256, "default-secret-change-me", data)
          |> Base.url_encode64(padding: false)

        assert json_response(get(conn, "/proxy/media/#{signature}/#{encoded}"), 403)
      end
    end

    test "internal addresses, directly or through a redirect", %{conn: conn} do
      internal = "http://169.254.169.254/latest" |> MediaProxy.url() |> URI.parse()
      assert json_response(get(conn, internal.path), 403)

      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://10.0.0.5:9200/")
        |> Plug.Conn.send_resp(302, "")
      end)

      assert json_response(get(conn, proxy_path()), 403)
    end
  end

  test "follows a relative redirect over http, naming the host it was asked for", %{conn: conn} do
    Config.set("media_proxy_cache_enabled", false)

    Req.Test.stub(__MODULE__, fn
      %{request_path: "/old.png"} = conn ->
        conn |> Plug.Conn.put_resp_header("location", "/new.png") |> Plug.Conn.send_resp(301, "")

      %{request_path: "/new.png"} = conn ->
        assert Plug.Conn.get_req_header(conn, "host") == ["203.0.113.10:8080"]
        Plug.Conn.send_resp(conn, 200, @body)
    end)

    path =
      "http://203.0.113.10:8080/old.png" |> MediaProxy.url() |> URI.parse() |> Map.get(:path)

    assert response(get(conn, path), 200) == @body
  end

  describe "when the origin refuses or fails" do
    setup do
      Config.set("media_proxy_cache_enabled", true)

      # Like alaraby.co.uk's CDN: an HTML "Access Denied" with a 403.
      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/html")
        |> Plug.Conn.send_resp(403, "<TITLE>Access Denied</TITLE>")
      end)

      :ok
    end

    test "serves an 'Image not available' placeholder instead of an error", %{conn: conn} do
      conn = get(conn, proxy_path())

      assert response(conn, 200) =~ "Image not available"
      assert [content_type | _] = get_resp_header(conn, "content-type")
      assert content_type =~ "image/svg+xml"
      # Not cached, so the real image shows once the origin serves it.
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end

    test "titles the placeholder by media kind", %{conn: conn} do
      path =
        "https://203.0.113.10/files/clip.mp4"
        |> MediaProxy.url()
        |> URI.parse()
        |> Map.get(:path)

      assert response(get(conn, path), 200) =~ "Video not available"
    end
  end
end
