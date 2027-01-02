defmodule Hybridsocial.Accounts.AccountErasureWorker do
  @moduledoc """
  Erases the accounts that were deleted more than `deleted_account_retention_days`
  ago (default 30), which is what "Delete account" promises. Runs hourly, with a
  tick on boot. `0` turns it off. See `AccountDeletion.erase/1`.
  """
  use GenServer

  alias Hybridsocial.Accounts.AccountDeletion
  alias Hybridsocial.Config

  require Logger

  @interval :timer.hours(1)
  @default_retention_days 30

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
    case run_once() do
      0 -> :ok
      n -> Logger.info("AccountErasureWorker: erased #{n} deleted account(s)")
    end

    Process.send_after(self(), :tick, @interval)
    {:noreply, state}
  end

  def run_once do
    case retention_days() do
      0 -> 0
      days -> AccountDeletion.erase_expired(days)
    end
  rescue
    e ->
      Logger.error("AccountErasureWorker crashed: #{Exception.message(e)}")
      0
  end

  # Erasing can't be undone, so a setting that makes no sense erases nothing.
  defp retention_days do
    case Config.get("deleted_account_retention_days", @default_retention_days) do
      n when is_integer(n) and n > 0 ->
        n

      n when is_binary(n) ->
        case Integer.parse(n) do
          {i, ""} when i > 0 -> i
          _ -> 0
        end

      _ ->
        0
    end
  end
end
