defmodule Hybridsocial.Notifications.RetentionWorker do
  @moduledoc """
  Periodically deletes read notifications older than the configured retention
  window. Default: 180 days. Tunable at runtime via the
  `notification_retention_days` instance setting.

  Unread notifications are never touched. Runs hourly, with an initial tick on
  boot so a restart doesn't wait a full hour.
  """
  use GenServer

  alias Hybridsocial.{Config, Notifications}

  require Logger

  @interval :timer.hours(1)
  @default_retention_days 180

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl true
  def init(_) do
    send(self(), :tick)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:tick, state) do
    case safely_prune() do
      n when n > 0 ->
        Logger.info("Notifications.RetentionWorker: pruned #{n} read notification(s)")

      _ ->
        :ok
    end

    Process.send_after(self(), :tick, @interval)
    {:noreply, state}
  end

  defp safely_prune do
    Notifications.prune_read(retention_days())
  rescue
    e ->
      Logger.error("Notifications.RetentionWorker crashed: #{Exception.message(e)}")
      0
  end

  defp retention_days do
    case Config.get("notification_retention_days", @default_retention_days) do
      n when is_integer(n) and n > 0 ->
        n

      n when is_binary(n) ->
        case Integer.parse(n) do
          {i, _} when i > 0 -> i
          _ -> @default_retention_days
        end

      _ ->
        @default_retention_days
    end
  end
end
