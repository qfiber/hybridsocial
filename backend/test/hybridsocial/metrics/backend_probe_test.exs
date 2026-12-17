defmodule Hybridsocial.Metrics.BackendProbeTest do
  use Hybridsocial.DataCase, async: true

  alias Hybridsocial.Metrics.{Collector, Probes, Query}

  test "reports the server's own memory" do
    {:ok, samples} = Probes.Backend.sample()
    values = Map.new(samples, fn {metric, value, :gauge} -> {metric, value} end)

    assert values["memory_binary_bytes"] > 0
    assert values["process_count"] > 10
    # Linux: what the kernel counts, so more than the VM's own processes
    assert values["memory_used_bytes"] > values["memory_processes_bytes"]
    assert values["memory_peak_bytes"] >= values["memory_used_bytes"]
  end

  test "the collector stores it every tick" do
    Collector.handle_info(:tick, %{counters: %{}})

    assert %{latest: %{v: bytes}} =
             Enum.find(
               Query.summary(),
               &(&1.service == "backend" and &1.metric == "memory_used_bytes")
             )

    assert bytes > 0
  end
end
