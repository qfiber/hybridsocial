defmodule Hybridsocial.OutageTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Hybridsocial.Outage

  @timeout {:error, %{reason: :timeout}}

  test "skips a service after a timeout, then tries it again" do
    capture_log(fn -> assert Outage.guard(:frozen, 50, fn -> @timeout end) == @timeout end)

    assert Outage.guard(:frozen, 50, fn -> flunk("should be skipped") end) ==
             {:error, :not_answering}

    Process.sleep(60)
    assert Outage.guard(:frozen, 50, fn -> {:ok, 1} end) == {:ok, 1}
  end

  test "keeps asking after any other error, and other services" do
    refused = {:error, %{reason: :econnrefused}}
    assert Outage.guard(:down, 1_000, fn -> refused end) == refused
    assert Outage.guard(:down, 1_000, fn -> {:ok, 1} end) == {:ok, 1}
  end
end
