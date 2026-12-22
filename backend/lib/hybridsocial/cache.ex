defmodule Hybridsocial.Cache do
  @moduledoc "Valkey-backed cache with automatic JSON serialization."

  @pool_size 5
  @local_counts :hybridsocial_local_counts

  # It normally answers within a millisecond.
  @timeout_ms 1_000
  @skip_ms 5_000

  def child_spec(_opts) do
    url = Application.get_env(:hybridsocial, :valkey_url, "redis://localhost:6379")

    connections =
      for i <- 0..(@pool_size - 1) do
        Supervisor.child_spec(
          {Redix, {url, [name: :"valkey_#{i}"]}},
          id: {Redix, i}
        )
      end

    # Only there to own the table.
    local_counts =
      {Agent, fn -> :ets.new(@local_counts, [:named_table, :public, write_concurrency: true]) end}

    children = [local_counts | connections]

    %{
      id: __MODULE__,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [children, [strategy: :one_for_one, name: Hybridsocial.Cache.Supervisor]]}
    }
  end

  def get(key) do
    case command(["GET", prefix(key)]) do
      {:ok, nil} -> nil
      {:ok, value} -> Jason.decode!(value)
      {:error, _} -> nil
    end
  end

  def set(key, value, ttl_seconds \\ 300) do
    json = Jason.encode!(value)
    command(["SETEX", prefix(key), to_string(ttl_seconds), json])
    :ok
  end

  def delete(key) do
    command(["DEL", prefix(key)])
    :ok
  end

  # Longer than the work should take; only matters if its node dies meanwhile.
  @lock_ms 30_000
  @wait_ms 100
  @max_waits 100

  @doc "The cached value, or what `fun` returns, which is then cached."
  def fetch(key, ttl_seconds, fun) do
    get(key) ||
      once(key, fn -> get(key) end, fn ->
        value = fun.()
        set(key, value, ttl_seconds)
        value
      end)
  end

  @doc """
  Does `work` once for everyone who asks for `name` at the same time, on any
  node. The others wait for `done` to return something, for 10 seconds at most;
  then, or when the cache is away, they do the work themselves.
  """
  def once(name, done, work, waits \\ @max_waits) do
    lock = prefix("lock:#{name}")
    token = Base.encode64(:crypto.strong_rand_bytes(9))

    case waits > 0 && command(["SET", lock, token, "NX", "PX", to_string(@lock_ms)]) do
      {:ok, "OK"} ->
        try do
          # It may have been finished just before we took the lock.
          done.() || work.()
        after
          unlock(lock, token)
        end

      {:ok, nil} ->
        Process.sleep(@wait_ms)
        done.() || once(name, done, work, waits - 1)

      _ ->
        work.()
    end
  end

  # Not if it ran out and someone else holds it by now.
  defp unlock(lock, token) do
    script = "if redis.call('get', KEYS[1]) == ARGV[1] then redis.call('del', KEYS[1]) end"
    command(["EVAL", script, "1", lock, token])
  end

  @doc """
  Counts up and returns `{:ok, count}`. While Valkey is away this node counts by
  itself, so that the request limits still hold.
  """
  def increment(key, ttl_seconds \\ 60) do
    case command(["INCR", prefix(key)]) do
      {:ok, count} ->
        if count == 1, do: command(["EXPIRE", prefix(key), to_string(ttl_seconds)])
        {:ok, count}

      {:error, _} ->
        {:ok, count_locally(key, ttl_seconds)}
    end
  end

  # shortcut: each node counts for itself, so with several nodes a limit is that
  # many times higher during an outage; share the counts in Postgres if it matters.
  defp count_locally(key, ttl_seconds) do
    now = System.monotonic_time(:second)
    forget_expired(key, now)
    if :rand.uniform(1_000) == 1, do: forget_expired(:_, now)
    :ets.update_counter(@local_counts, key, {2, 1}, {key, 0, now + ttl_seconds})
  end

  defp forget_expired(key, now) do
    :ets.select_delete(@local_counts, [{{key, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
  end

  def exists?(key) do
    case command(["EXISTS", prefix(key)]) do
      {:ok, 1} -> true
      _ -> false
    end
  end

  def flush_pattern(pattern) do
    case command(["KEYS", prefix(pattern)]) do
      {:ok, keys} when keys != [] -> command(["DEL" | keys])
      _ -> :ok
    end
  end

  defp command(cmd) do
    idx = :erlang.phash2(self(), @pool_size)

    Hybridsocial.Outage.guard(:valkey, @skip_ms, fn ->
      Redix.command(:"valkey_#{idx}", cmd, timeout: @timeout_ms)
    end)
  rescue
    ArgumentError -> {:error, :not_connected}
  end

  defp prefix(key), do: "hs:#{key}"
end
