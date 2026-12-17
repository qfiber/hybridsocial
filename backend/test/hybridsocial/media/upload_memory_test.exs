defmodule Hybridsocial.Media.UploadMemoryTest do
  use ExUnit.Case, async: true

  alias Hybridsocial.Media.{Conversions, Hash, Validator}
  alias Hybridsocial.Media.Backends.FilePut

  @size 20 * 1024 * 1024

  defmodule Bucket do
    import Plug.Conn

    def init(test), do: test

    def call(conn, test) do
      {conn, hash, size} = read(conn, :crypto.hash_init(:sha256), 0)

      send(
        test,
        {:put, conn.request_path, conn.query_string, Map.new(conn.req_headers), hash, size}
      )

      send_resp(conn, if(conn.request_path =~ "refused", do: 403, else: 200), "")
    end

    defp read(conn, hash, size) do
      case read_body(conn) do
        {:ok, part, conn} ->
          hash = :crypto.hash_final(:crypto.hash_update(hash, part))
          {conn, Base.encode16(hash, case: :lower), size + byte_size(part)}

        {:more, part, conn} ->
          read(conn, :crypto.hash_update(hash, part), size + byte_size(part))
      end
    end
  end

  setup do
    path = Path.join(System.tmp_dir!(), "big_#{System.unique_integer([:positive])}.mp4")
    content = <<0, 0, 0, 24, "ftypisom">> <> :crypto.strong_rand_bytes(@size)
    File.write!(path, content)
    on_exit(fn -> File.rm(path) end)
    %{path: path, hash: Hash.compute_hash_from_binary(content), size: byte_size(content)}
  end

  # A file read whole is one big block that its process holds on to
  defp held_blocks(fun) do
    parent = self()

    pid =
      spawn_link(fn ->
        result = fun.()
        {:binary, blocks} = Process.info(self(), :binary)
        send(parent, {self(), result, blocks |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> 0 end)})
      end)

    receive do: ({^pid, result, biggest} -> {result, biggest}), after: (30_000 -> flunk("slow"))
  end

  test "type and hash come from the file in small pieces", %{path: path, hash: hash} do
    assert {{:ok, "video/mp4"}, biggest} =
             held_blocks(fn -> Validator.file_content_type(path) end)

    assert biggest < 1024 * 1024

    assert {{:ok, ^hash}, biggest} = held_blocks(fn -> Hash.compute_hash(path) end)
    assert biggest < 1024 * 1024
  end

  test "an empty or missing file is refused", %{path: path} do
    File.write!(path, "")
    assert {:error, :invalid_content_type} = Validator.file_content_type(path)
    assert {:error, :enoent} = Validator.file_content_type(path <> "x")
    assert {:error, {:file_read_error, :enoent}} = Hash.compute_hash(path <> "x")
  end

  test "a file is sent to the bucket whole, signed, with its length", ctx do
    server = start_supervised!({Bandit, plug: {Bucket, self()}, port: 0, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    overrides = [
      scheme: "http",
      host: "127.0.0.1",
      port: port,
      region: "auto",
      access_key_id: "key",
      secret_access_key: "secret"
    ]

    headers = [{"content-type", "video/mp4"}, {"x-amz-acl", "public-read"}]

    assert {:ok, biggest} =
             held_blocks(fn ->
               FilePut.put(ctx.path, "bucket", "videos/a.mp4", headers, overrides)
             end)

    assert biggest < 1024 * 1024

    assert_received {:put, "/bucket/videos/a.mp4", query, sent, hash, size}
    assert {hash, size} == {ctx.hash, ctx.size}
    assert sent["content-length"] == to_string(ctx.size)
    assert sent["content-type"] == "video/mp4"
    assert URI.decode_query(query)["X-Amz-SignedHeaders"] == "host;x-amz-acl"

    assert {:error, {:http_error, 403, _}} =
             FilePut.put(ctx.path, "bucket", "refused", headers, overrides)
  end

  test "conversions wait for a place, then give up" do
    start_supervised!({Conversions, name: :two_places})
    test = self()

    hold = fn ->
      Conversions.run(
        fn ->
          send(test, {:in, self()})
          receive do: (:go -> :done)
        end,
        5_000,
        :two_places
      )
    end

    tasks = for _ <- 1..3, do: Task.async(hold)
    assert_receive {:in, first}
    assert_receive {:in, second}
    refute_receive {:in, _}, 50
    assert {:error, :busy} = Conversions.run(fn -> :ran end, 20, :two_places)

    send(first, :go)
    assert_receive {:in, third}
    Enum.each([second, third], &send(&1, :go))
    assert Task.await_many(tasks) == [:done, :done, :done]

    # A conversion that crashes gives its place back
    for _ <- 1..3 do
      assert_raise RuntimeError, fn -> Conversions.run(fn -> raise "x" end, 500, :two_places) end
    end

    assert Conversions.run(fn -> :ran end, 500, :two_places) == :ran
  end
end
