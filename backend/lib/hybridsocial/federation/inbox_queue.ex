defmodule Hybridsocial.Federation.InboxQueue do
  @moduledoc """
  Activities that arrived from other servers and wait to be processed, in the
  `federation_inbox` table, so the sender doesn't wait for it. A row is deleted
  once handled.

  Activities of one author that came through the same sender are handled in
  order: a Delete must not overtake its Create. `sender` holds both, so nobody
  can hold up someone else's by sending forged ones.
  """

  import Ecto.Query

  require Logger

  alias Hybridsocial.Federation

  alias Hybridsocial.Federation.{
    Containment,
    Inbox,
    InboxItem,
    InboxWorker,
    ObjectResolver
  }

  alias Hybridsocial.Repo

  @max_attempts 3
  # Still running after this long, it was cut off (node restarted).
  @stuck_after_seconds 300

  @doc "Stores an activity that `authorize/2` let through."
  def enqueue(activity, key_id) do
    Repo.insert!(%InboxItem{
      body: Jason.encode!(activity),
      key_id: key_id,
      sender: "#{key_id} #{activity["actor"]}",
      run_at: DateTime.utc_now()
    })

    if Application.get_env(:hybridsocial, :federation_inbox_inline, false),
      do: drain(),
      else: InboxWorker.wake()

    :ok
  end

  # For tests, which look at the outcome right after the request.
  defp drain do
    case claim(10) do
      [] ->
        :ok

      items ->
        Enum.each(items, &process/1)
        drain()
    end
  end

  @doc "Takes up to `limit` activities to process now, oldest first."
  def claim(limit) do
    now = DateTime.utc_now()

    # One waiting to be tried again doesn't hold up the rest.
    earlier =
      from(e in InboxItem,
        where:
          fragment("md5(?) = md5(?)", e.sender, parent_as(:item).sender) and
            e.id < parent_as(:item).id and (e.running or e.attempts == 0)
      )

    {:ok, items} =
      Repo.transaction(fn ->
        ids =
          from(i in InboxItem,
            as: :item,
            where: i.run_at <= ^now and i.attempts < @max_attempts and not exists(earlier),
            order_by: i.id,
            limit: ^limit,
            lock: "FOR UPDATE SKIP LOCKED",
            select: i.id
          )
          |> Repo.all()

        {_count, items} =
          from(i in InboxItem, where: i.id in ^ids, select: i)
          |> Repo.update_all(
            set: [running: true, run_at: DateTime.add(now, @stuck_after_seconds, :second)],
            inc: [attempts: 1]
          )

        items
      end)

    Enum.sort_by(items, & &1.id)
  end

  @doc "Handles one claimed activity. Only a crash makes it be tried again."
  def process(%InboxItem{} = item) do
    activity = Jason.decode!(item.body)

    # The same activity often comes through more than one server.
    unless processed?(activity), do: handle(activity, item.key_id)

    Repo.delete_all(from i in InboxItem, where: i.id == ^item.id)
    # The sender's next one may have been waiting for this.
    InboxWorker.wake()
    :ok
  catch
    kind, reason ->
      Logger.error("Inbox crashed: " <> Exception.format(kind, reason, __STACKTRACE__))
      try_later(item)
  end

  # Out of attempts, `sweep/0` removes it.
  defp try_later(item) do
    run_at = DateTime.add(DateTime.utc_now(), item.attempts * 60, :second)

    from(i in InboxItem, where: i.id == ^item.id)
    |> Repo.update_all(set: [running: false, run_at: run_at])
  end

  @doc "Removes what crashed, or took the node down with it, every time."
  def sweep do
    now = DateTime.utc_now()

    {count, _} =
      from(i in InboxItem, where: i.attempts >= @max_attempts and i.run_at <= ^now)
      |> Repo.delete_all()

    if count > 0, do: Logger.error("Inbox gave up on #{count} activities")
    :ok
  end

  defp handle(activity, key_id) do
    case authorize_and_process(activity, key_id) do
      {:ok, _result} ->
        record_processed(activity)

      # Nothing here to apply it to. Log the type to show what we drop.
      {:error, reason}
      when reason in [:unsupported_activity_type, :unsupported_object_type, :post_not_found] ->
        type = inspect(activity["type"])
        object_type = inspect(is_map(activity["object"]) && activity["object"]["type"])
        Logger.info("Inbox ignored #{type} (object #{object_type}): #{reason}")

      {:error, reason} ->
        Logger.warning("Inbox processing failed: #{inspect(reason)}")
    end
  end

  @doc "Whether an activity with this id was already applied."
  def processed?(%{"id" => id}) when is_binary(id), do: Federation.deduplicate?(hash(id))
  def processed?(_activity), do: false

  # Only once it was applied: a forged one must not shut out the real one.
  defp record_processed(%{"id" => id}) when is_binary(id),
    do: Federation.record_dedup(hash(id), id)

  defp record_processed(_activity), do: :ok

  defp hash(id), do: :crypto.hash(:sha256, id) |> Base.encode16(case: :lower)

  @doc """
  Whether the server that signed this may speak for its actor. Without this,
  any valid fediverse key could sign an activity claiming to be someone else's.

  `{:ok, :sender}` when key and actor are on the same server: same-origin
  signing is what every spec-compliant peer does. `{:ok, {:origin, object_id}}`
  for one that a relay or a reply-forwarding server passed on: its copy isn't
  trusted, but the object can be fetched from the author's own server.
  """
  def authorize(_activity, nil), do: {:ok, :sender}

  def authorize(%{"actor" => actor_url} = activity, key_id)
      when is_binary(actor_url) and is_binary(key_id) do
    actor_origin = origin(actor_url)
    key_origin = origin(key_id)

    cond do
      is_nil(actor_origin) or is_nil(key_origin) ->
        Logger.warning("Inbox: missing origin on actor=#{actor_url} keyId=#{key_id}")
        {:error, :signature_invalid}

      actor_origin == key_origin ->
        {:ok, :sender}

      true ->
        authorize_forwarded(activity, actor_origin)
    end
  end

  def authorize(_activity, _key_id), do: {:error, :missing_actor}

  defp authorize_forwarded(activity, actor_origin) do
    object_id = Containment.get_object(activity)

    cond do
      # Only these can be rebuilt from the object alone. Its existence proves
      # nothing about a Delete, a Like or a pin someone claims the author sent.
      activity["type"] not in ["Create", "Update"] ->
        log_forward_reject("type can't be verified from its object", activity)
        {:error, :signature_invalid}

      is_nil(object_id) ->
        log_forward_reject("no dereferenceable object", activity)
        {:error, :signature_invalid}

      origin(object_id) != actor_origin ->
        # The object isn't hosted on the claimed author's server.
        log_forward_reject("object #{object_id} off actor origin #{actor_origin}", activity)
        {:error, :signature_invalid}

      true ->
        {:ok, {:origin, object_id}}
    end
  end

  defp authorize_and_process(activity, key_id) do
    case authorize(activity, key_id) do
      {:ok, :sender} -> Inbox.process(activity)
      {:ok, {:origin, object_id}} -> process_from_origin(activity, object_id)
      error -> error
    end
  end

  defp process_from_origin(activity, object_id) do
    case ObjectResolver.resolve(object_id) do
      {:ok, obj} when is_map(obj) ->
        if activity["actor"] in author_ids(obj) do
          Logger.info("Inbox: accepted forwarded activity via origin fetch of #{object_id}")
          # Trust ONLY the freshly-fetched object, not the forwarder's.
          activity
          |> Map.merge(%{"object" => obj, "to" => obj["to"], "cc" => obj["cc"]})
          |> Inbox.process()
        else
          log_forward_reject("fetched object attributedTo mismatch (#{object_id})", activity)
          {:error, :signature_invalid}
        end

      other ->
        log_forward_reject("dereference failed #{inspect(other)} (#{object_id})", activity)
        {:error, :signature_invalid}
    end
  end

  # attributedTo/actor may be a bare id, an embedded map, or a list of either.
  defp author_ids(obj) do
    for author <- List.wrap(obj["attributedTo"] || obj["actor"]) do
      if is_map(author), do: author["id"], else: author
    end
  end

  # `ld_signed` and `public` measure whether verifying Linked Data
  # signatures (RsaSignature2017, which Mastodon attaches to forwarded
  # activities) would recover these: an unsigned or non-public activity
  # can't be recovered that way.
  defp log_forward_reject(why, activity) do
    actor = Containment.get_actor(activity)
    ld_signed = is_map(activity["signature"])

    public =
      [activity["to"], activity["cc"]]
      |> Enum.flat_map(&List.wrap/1)
      |> Enum.any?(
        &(&1 in ["https://www.w3.org/ns/activitystreams#Public", "as:Public", "Public"])
      )

    Logger.warning(
      "Inbox: forwarded activity rejected — #{why} (actor #{inspect(actor)}) " <>
        "ld_signed=#{ld_signed} public=#{public} type=#{activity["type"]}"
    )
  end

  defp origin(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when is_binary(scheme) and is_binary(host) ->
        port = if URI.parse(url).port, do: ":#{URI.parse(url).port}", else: ""
        "#{scheme}://#{host}#{port}"

      _ ->
        nil
    end
  end
end
