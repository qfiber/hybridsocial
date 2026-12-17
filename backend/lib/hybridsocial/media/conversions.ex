defmodule Hybridsocial.Media.Conversions do
  @moduledoc """
  Limits how many uploads are converted at once. Each one starts outside
  programs (exiftool, vips, ffmpeg) that take CPU and memory of their own, so
  a burst of uploads waits its turn here.
  """

  @behaviour NimblePool

  @at_once 2
  @max_wait_ms 30_000

  def child_spec(opts) do
    opts = Keyword.merge([worker: {__MODULE__, nil}, pool_size: @at_once, name: __MODULE__], opts)
    Supervisor.child_spec({NimblePool, opts}, id: opts[:name])
  end

  @doc "Runs `fun` when a place is free, or returns `{:error, :busy}` after `max_wait` ms."
  def run(fun, max_wait \\ @max_wait_ms, pool \\ __MODULE__) do
    NimblePool.checkout!(pool, :checkout, fn _from, nil -> {fun.(), nil} end, max_wait)
  catch
    :exit, {:timeout, {NimblePool, :checkout, _}} -> {:error, :busy}
  end

  @impl NimblePool
  def init_worker(state), do: {:ok, nil, state}

  @impl NimblePool
  def handle_checkout(:checkout, _from, worker, state), do: {:ok, nil, worker, state}
end
