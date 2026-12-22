defmodule Hybridsocial.Outage do
  @moduledoc """
  Skips a service that has stopped answering. One that is down refuses at once,
  but a frozen one would make every request wait for its timeout.
  """

  require Logger

  @doc """
  Runs `fun`, unless `service` timed out in the last `skip_ms`: then returns
  `{:error, :not_answering}` right away.
  """
  def guard(service, skip_ms, fun) do
    key = {__MODULE__, service}
    now = System.monotonic_time(:millisecond)

    if now < :persistent_term.get(key, now) do
      {:error, :not_answering}
    else
      result = fun.()

      if match?({:error, %{reason: :timeout}}, result) do
        Logger.warning("#{service} is not answering, skipping it for #{skip_ms} ms")
        :persistent_term.put(key, System.monotonic_time(:millisecond) + skip_ms)
      end

      result
    end
  end
end
