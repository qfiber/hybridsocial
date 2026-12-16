defmodule Hybridsocial.Federation.QueueWorker do
  @moduledoc """
  Works through a queue kept in a database table, with at most `max` tasks at
  once on this node. As the queue is the table, a restart loses nothing.

  Options: `name`, `max`, `claim` (takes a limit, returns rows that no other
  node gets too), `process` (handles one row) and `sweep` (runs once a minute,
  to put back what was cut off midway).
  """

  use GenServer

  require Logger

  alias Hybridsocial.Federation.DeliveryTaskSupervisor

  @sweep_interval :timer.minutes(1)

  def start_link(opts) do
    GenServer.start_link(__MODULE__, Map.new(opts), name: opts[:name])
  end

  @doc "Tells the worker that there may be new rows in the table."
  def wake(name), do: GenServer.cast(name, :wake)

  @impl true
  def init(queue) do
    Process.send_after(self(), :sweep, 5_000)
    # `more?`: whether the table may hold rows not yet taken.
    {:ok, Map.merge(queue, %{running: MapSet.new(), more?: true})}
  end

  @impl true
  def handle_cast(:wake, state), do: {:noreply, dispatch(%{state | more?: true})}

  @impl true
  def handle_info(:sweep, state) do
    guarded(state, state.sweep)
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
    case state.max - MapSet.size(state.running) do
      0 ->
        state

      free ->
        rows = guarded(state, fn -> state.claim.(free) end) || []

        started =
          for row <- rows, into: state.running do
            Task.Supervisor.async_nolink(DeliveryTaskSupervisor, fn -> state.process.(row) end).ref
          end

        %{state | running: started, more?: length(rows) == free}
    end
  end

  # The database being away must not take the worker down with it.
  defp guarded(state, fun) do
    fun.()
  rescue
    e ->
      Logger.error("#{inspect(state.name)}: #{Exception.message(e)}")
      nil
  end
end
