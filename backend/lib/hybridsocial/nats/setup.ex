defmodule Hybridsocial.Nats.Setup do
  @moduledoc """
  Removes the JetStream streams that earlier versions created. Nothing reads
  them, and EVENTS kept a day of posts in memory. Live events use plain NATS;
  what must survive a restart is queued in Postgres. Stops once done.
  """

  use GenServer, restart: :transient
  require Logger

  @unused ~w(FEDERATION EVENTS JOBS)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Process.send_after(self(), :setup, 3_000)
    {:ok, nil}
  end

  @impl true
  def handle_info(:setup, state) do
    if Hybridsocial.Nats.connected?() and Enum.all?(@unused, &delete_stream/1) do
      {:stop, :normal, state}
    else
      Process.send_after(self(), :setup, 5_000)
      {:noreply, state}
    end
  end

  # Any answer will do: a stream that isn't there is reported as an error.
  defp delete_stream(name) do
    subject = "$JS.API.STREAM.DELETE.#{name}"

    match?(
      {:ok, _},
      Gnat.request(Hybridsocial.Nats.connection(), subject, "", receive_timeout: 5_000)
    )
  end
end
