defmodule Hybridsocial.Streaming.NatsBridge do
  @moduledoc """
  Passes live events from other nodes on to this node's Phoenix.PubSub, so the
  streams open here get them too. See `Hybridsocial.Streaming` for the sender.
  """

  use GenServer
  require Logger

  alias Hybridsocial.Streaming

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Process.send_after(self(), :subscribe, 5_000)
    {:ok, nil}
  end

  @impl true
  def handle_info(:subscribe, state) do
    case Hybridsocial.Nats.subscribe(Streaming.nats_subject()) do
      {:ok, _sid} -> :ok
      {:error, _reason} -> Process.send_after(self(), :subscribe, 5_000)
    end

    {:noreply, state}
  end

  def handle_info({:msg, %{body: body}}, state) do
    case Jason.decode(body) do
      {:ok, message} -> Streaming.receive_remote(message)
      {:error, _} -> Logger.debug("NATS bridge: invalid JSON")
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}
end
