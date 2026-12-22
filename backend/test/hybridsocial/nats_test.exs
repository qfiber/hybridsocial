defmodule Hybridsocial.NatsTest do
  # Not async: sets the server's address, and the processes have fixed names.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Hybridsocial.Nats
  alias Hybridsocial.Streaming.NatsBridge

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    previous = Application.get_env(:hybridsocial, :nats_url)
    Application.put_env(:hybridsocial, :nats_url, "nats://127.0.0.1:#{port}")
    on_exit(fn -> Application.put_env(:hybridsocial, :nats_url, previous) end)

    %{listener: listener}
  end

  test "keeps running while NATS is away", %{listener: listener} do
    :gen_tcp.close(listener)

    capture_log(fn ->
      pid = start_supervised!(Nats)
      refute Nats.connected?()
      send(pid, :connect)
      refute Nats.connected?()

      assert Process.whereis(Nats) == pid
      assert Nats.publish("subject", %{}) == {:error, :not_connected}
    end)
  end

  test "reconnects and subscribes again after an outage", %{listener: listener} do
    capture_log(fn ->
      nats = start_supervised!(Nats)
      socket = accept(listener)
      assert Nats.connected?()

      bridge = start_supervised!({NatsBridge, retry: 50})
      assert receive_until(socket, "SUB live.events")

      connection = Process.monitor(Nats.connection())
      :gen_tcp.close(socket)
      assert_receive {:DOWN, ^connection, _, _, _}, 1_000
      refute Nats.connected?()

      send(nats, :connect)
      socket = accept(listener)
      assert Nats.connected?()
      assert Process.whereis(Nats) == nats

      assert receive_until(socket, "SUB live.events")
      assert Process.whereis(NatsBridge) == bridge
    end)
  end

  defp accept(listener) do
    {:ok, socket} = :gen_tcp.accept(listener, 2_000)
    :ok = :gen_tcp.send(socket, ~s(INFO {"headers":true,"max_payload":1048576}\r\n))
    socket
  end

  defp receive_until(socket, text, seen \\ "") do
    if seen =~ text do
      true
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 2_000)
      receive_until(socket, text, seen <> data)
    end
  end
end
