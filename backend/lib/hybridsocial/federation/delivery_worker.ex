defmodule Hybridsocial.Federation.DeliveryWorker do
  @moduledoc """
  Sends the activities queued in `federation_deliveries`, at most
  `@max_running` at once on this node, however many servers a post goes to.
  Every delivery uses the database, whose connections it shares with visitors.

  The queue is the table itself, so a restart loses nothing. Once a minute it
  also re-queues what failed for a passing reason or was cut off midway.
  """

  use GenServer

  require Logger

  alias Hybridsocial.Federation.{DeliveryTaskSupervisor, Publisher}

  @max_running 20
  @sweep_interval :timer.minutes(1)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Tells the worker that there are new deliveries in the table."
  def wake, do: GenServer.cast(__MODULE__, :wake)

  @impl true
  def init(_opts) do
    Process.send_after(self(), :sweep, 5_000)
    # `more?`: whether the table may hold deliveries not yet taken.
    {:ok, %{running: MapSet.new(), more?: true}}
  end

  @impl true
  def handle_cast(:wake, state), do: {:noreply, dispatch(%{state | more?: true})}

  @impl true
  def handle_info(:sweep, state) do
    guarded(fn -> Publisher.retry_failed_deliveries() end)
    Process.send_after(self(), :sweep, @sweep_interval)
    {:noreply, dispatch(%{state | more?: true})}
  end

  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(state, ref)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, finished(state, ref)}

  def handle_info(_msg, state), do: {:noreply, state}

  defp finished(state, ref), do: dispatch(%{state | running: MapSet.delete(state.running, ref)})

  defp dispatch(%{more?: false} = state), do: state

  defp dispatch(state) do
    case @max_running - MapSet.size(state.running) do
      0 ->
        state

      free ->
        deliveries = guarded(fn -> Publisher.claim_pending(free) end) || []

        started =
          for delivery <- deliveries, into: state.running do
            Task.Supervisor.async_nolink(DeliveryTaskSupervisor, Publisher, :process_delivery, [
              delivery
            ]).ref
          end

        %{state | running: started, more?: length(deliveries) == free}
    end
  end

  # The database being away must not take the worker down with it.
  defp guarded(fun) do
    fun.()
  rescue
    e ->
      Logger.error("Federation deliveries: #{Exception.message(e)}")
      nil
  end
end
