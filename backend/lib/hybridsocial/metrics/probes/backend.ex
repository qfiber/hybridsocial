defmodule Hybridsocial.Metrics.Probes.Backend do
  @moduledoc """
  This server's own memory. The total and peak come from the operating system
  (what the kernel counts when it runs out); the rest is the Erlang VM's split
  of it, which shows what kind of data grew.
  """

  def sample do
    memory = :erlang.memory()

    {:ok,
     os_samples() ++
       [
         {"memory_processes_bytes", memory[:processes], :gauge},
         {"memory_binary_bytes", memory[:binary], :gauge},
         {"memory_ets_bytes", memory[:ets], :gauge},
         {"process_count", :erlang.system_info(:process_count), :gauge}
       ]}
  end

  # Linux only; elsewhere the file is missing and these two are left out.
  defp os_samples do
    case File.read("/proc/self/status") do
      {:ok, status} ->
        for {field, metric} <- [{"VmRSS", "memory_used_bytes"}, {"VmHWM", "memory_peak_bytes"}],
            [_, kb] <- [Regex.run(~r/^#{field}:\s+(\d+) kB$/m, status)] do
          {metric, String.to_integer(kb) * 1024, :gauge}
        end

      {:error, _} ->
        []
    end
  end
end
