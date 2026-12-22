defmodule Hybridsocial.PushTest do
  # async: false: runtime config (Config.Store) and the HTTP stub are global.
  use HybridsocialWeb.ConnCase, async: false

  import Ecto.Query

  alias Hybridsocial.{Config, Messaging, Notifications, Repo}
  alias Hybridsocial.Push.{Delivery, Subscription, Vapid}

  # A public address rather than a name, so the host check needs no DNS.
  @endpoint_url "https://203.0.113.10:8443/push/abc"

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    start_supervised!(Config.Store)
    # Made on first use.
    assert Vapid.public_key()

    Application.put_env(:hybridsocial, :push_req_options, plug: {Req.Test, __MODULE__})
    on_exit(fn -> Application.delete_env(:hybridsocial, :push_req_options) end)

    {public, private} = :crypto.generate_key(:ecdh, :prime256v1)
    auth = :crypto.strong_rand_bytes(16)
    keys = %{"p256dh" => encode(public), "auth" => encode(auth)}
    {:ok, user: create_trusted_user("push_user"), keys: keys, device: {public, private, auth}}
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)

  defp subscribe(user, keys, endpoint \\ @endpoint_url) do
    build_conn()
    |> auth_conn(user)
    |> post("/api/v1/push/subscription", %{
      "subscription" => %{"endpoint" => endpoint, "keys" => keys}
    })
  end

  defp service_answers(status, headers \\ []) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:pushed, Map.new(conn.req_headers), body})

      headers
      |> Enum.reduce(conn, fn {k, v}, conn -> Plug.Conn.put_resp_header(conn, k, v) end)
      |> Plug.Conn.send_resp(status, "")
    end)
  end

  defp run_queue, do: 20 |> Delivery.claim() |> Enum.each(&Delivery.process/1)

  # The device's side of RFC 8291, written apart from the code under test.
  defp decrypt(body, {public, private, auth}) do
    <<salt::binary-size(16), _rs::32, 65, server::binary-size(65), sealed::binary>> = body
    shared = :crypto.compute_key(:ecdh, server, private, :prime256v1)
    mac = &:crypto.mac(:hmac, :sha256, &1, &2)
    ikm = auth |> mac.(shared) |> mac.("WebPush: info\0" <> public <> server <> <<1>>)
    prk = mac.(salt, ikm)
    key = prk |> mac.("Content-Encoding: aes128gcm\0" <> <<1>>) |> binary_part(0, 16)
    nonce = prk |> mac.("Content-Encoding: nonce\0" <> <<1>>) |> binary_part(0, 12)
    size = byte_size(sealed) - 16
    <<text::binary-size(size), tag::binary>> = sealed
    plain = :crypto.crypto_one_time_aead(:aes_128_gcm, key, nonce, text, "", tag, false)
    plain |> String.trim_trailing(<<2>>) |> Jason.decode!()
  end

  describe "subscribing" do
    test "stores a device, with an address of any usual length", %{user: user, keys: keys} do
      long = @endpoint_url <> String.duplicate("x", 600)
      assert %{"endpoint" => ^long} = user |> subscribe(keys, long) |> json_response(201)
    end

    test "refuses an unsafe address and unusable keys", %{user: user, keys: keys} do
      off_curve = encode(<<4>> <> String.duplicate(<<1>>, 64))

      for {keys, endpoint} <- [
            {keys, "http://203.0.113.10/push"},
            {keys, "https://user:pass@203.0.113.10/push"},
            {keys, nil},
            {%{keys | "auth" => "short"}, @endpoint_url},
            {%{keys | "p256dh" => off_curve}, @endpoint_url},
            {"nonsense", @endpoint_url}
          ] do
        assert user |> subscribe(keys, endpoint) |> json_response(422)
      end

      refute Repo.exists?(Subscription)
    end

    test "is refused while the server has push turned off", %{user: user, keys: keys} do
      assert %{enabled: true} = Hybridsocial.Instance.info().configuration.push
      Config.set("push_enabled", false)

      assert %{"error" => "push.disabled"} = user |> subscribe(keys) |> json_response(403)
      assert %{enabled: false, services: []} = Hybridsocial.Instance.info().configuration.push
    end
  end

  describe "sending" do
    setup %{user: user, keys: keys} do
      assert user |> subscribe(keys) |> json_response(201)
      :ok
    end

    test "only the device can read it, and nothing replaces anything", ctx do
      service_answers(201)
      payload = %{title: "Hello", data: %{type: "mention"}}
      assert {:ok, 1} = Delivery.send_to_user(ctx.user.id, payload)
      run_queue()

      assert_received {:pushed, headers, body}
      assert %{"title" => "Hello"} = decrypt(body, ctx.device)
      assert headers["urgency"] == "high"
      refute Map.has_key?(headers, "topic")

      "vapid t=" <> token = headers["authorization"]
      [_, claims, _] = token |> String.split(",") |> hd() |> String.split(".")
      claims = claims |> Base.url_decode64!(padding: false) |> Jason.decode!()
      # The port is part of who the token is for.
      assert claims["aud"] == "https://203.0.113.10:8443"

      refute Repo.exists?(Delivery)
    end

    test "a likes notification may wait", %{user: user} do
      service_answers(201)
      Delivery.send_to_user(user.id, %{title: "Hello", data: %{type: "reaction"}})
      run_queue()
      assert_received {:pushed, %{"urgency" => "normal"}, _body}
    end

    test "tries again when the service says so, then gives up", %{user: user} do
      service_answers(429, [{"retry-after", "900"}])
      Delivery.send_to_user(user.id, %{title: "Hello"})
      run_queue()

      assert %{attempts: 1, run_at: run_at} = Repo.one!(Delivery)
      assert_in_delta DateTime.diff(run_at, DateTime.utc_now()), 900, 5
      assert Delivery.claim(20) == []

      in_an_hour =
        DateTime.utc_now() |> DateTime.add(3600) |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

      service_answers(503, [{"retry-after", in_an_hour}])
      Repo.update_all(Delivery, set: [run_at: DateTime.utc_now()])
      run_queue()
      assert_in_delta DateTime.diff(Repo.one!(Delivery).run_at, DateTime.utc_now()), 3600, 5

      for _ <- 3..6 do
        Repo.update_all(Delivery, set: [run_at: DateTime.utc_now()])
        run_queue()
      end

      refute Repo.exists?(Delivery)
      assert Repo.exists?(Subscription)
    end

    test "a dead address is removed with all that waits for it", %{user: user} do
      service_answers(410)
      for _ <- 1..3, do: Delivery.send_to_user(user.id, %{title: "Hello"})
      run_queue()

      refute Repo.exists?(Subscription)
      refute Repo.exists?(Delivery)
    end

    test "a message that is refused is not sent again", %{user: user} do
      service_answers(413)
      Delivery.send_to_user(user.id, %{title: "Hello"})
      run_queue()

      refute Repo.exists?(Delivery)
      assert Repo.exists?(Subscription)
    end

    test "nothing is sent once push is turned off", %{user: user} do
      service_answers(201)
      Delivery.send_to_user(user.id, %{title: "Hello"})
      Config.set("push_enabled", false)
      run_queue()

      refute_received {:pushed, _, _}
      refute Repo.exists?(Delivery)
    end

    test "what a restart cut off during its last attempt is cleaned up", %{user: user} do
      Delivery.send_to_user(user.id, %{title: "Hello"})
      Repo.update_all(Delivery, set: [attempts: 6])
      Delivery.sweep()
      refute Repo.exists?(Delivery)
    end
  end

  describe "direct messages" do
    setup %{user: user, keys: keys} do
      assert user |> subscribe(keys) |> json_response(201)
      sender = create_trusted_user("push_sender")
      # As long as a name from another server can be.
      Repo.update_all(
        from(i in Hybridsocial.Accounts.Identity, where: i.id == ^sender.id),
        set: [display_name: String.duplicate("م", 250)]
      )

      {:ok, conversation} = Messaging.find_or_create_direct(sender.id, user.id)
      {:ok, sender: sender, conversation: conversation}
    end

    defp message(ctx),
      do: Messaging.send_message(ctx.conversation.id, ctx.sender.id, %{"content" => "secret"})

    test "are pushed at once, without their text, small enough for Apple", ctx do
      service_answers(201)
      assert {:ok, _} = message(ctx)

      # Only to the other side.
      assert %{urgency: "high", payload: json} = Repo.one!(Delivery)
      refute json =~ "secret"
      assert Jason.decode!(json)["data"]["url"] == "/messages/#{ctx.conversation.id}"

      run_queue()
      assert_received {:pushed, _headers, body}
      # The relay adds base64 and about 200 bytes; Apple's limit is 4096.
      assert byte_size(Base.encode64(body)) < 3500
    end

    test "are not pushed from a muted conversation, or when turned off", ctx do
      Messaging.mute_conversation(ctx.conversation.id, ctx.user.id)
      assert {:ok, _} = message(ctx)
      refute Repo.exists?(Delivery)

      Messaging.unmute_conversation(ctx.conversation.id, ctx.user.id)
      off = %{"type" => "direct_message", "push" => false}

      build_conn()
      |> auth_conn(ctx.user)
      |> patch("/api/v1/notification_preferences", off)
      |> json_response(200)

      assert {:ok, _} = message(ctx)
      refute Repo.exists?(Delivery)
    end
  end

  describe "the admin test" do
    test "reports on each of the admin's own devices", %{user: user, keys: keys} do
      service_answers(403)
      admin = create_admin("push_admin")
      assert admin |> subscribe(keys) |> json_response(201)

      assert %{"devices" => [device]} =
               build_conn()
               |> admin_conn(admin)
               |> post("/api/v1/admin/push/test")
               |> json_response(200)

      assert device == %{
               "service" => "203.0.113.10",
               "status" => "failed",
               "detail" => "HTTP 403"
             }

      assert build_conn()
             |> admin_conn(user)
             |> post("/api/v1/admin/push/test")
             |> json_response(403)
    end
  end

  test "a notification says what to open", %{user: user, keys: keys} do
    assert user |> subscribe(keys) |> json_response(201)
    post_id = Ecto.UUID.generate()
    actor = create_trusted_user("push_actor")
    # In place of the worker, to know when the push is queued.
    Process.register(self(), Hybridsocial.Push.DeliveryWorker)

    {:ok, _} =
      Notifications.create_notification(%{
        recipient_id: user.id,
        actor_id: actor.id,
        type: "mention",
        target_type: "post",
        target_id: post_id
      })

    assert_receive {:"$gen_cast", :wake}, 1000

    assert %{"data" => %{"url" => url, "target_id" => ^post_id}} =
             Jason.decode!(Repo.one!(Delivery).payload)

    assert url == "/post/#{post_id}"
  end
end
