defmodule Hybridsocial.Push.Delivery do
  @moduledoc """
  Sends Web Push to browsers and phones. Google and UnifiedPush take it
  directly; Apple's apps get it through the relay in `push-relay/`.

  The `push_deliveries` table is the queue. A row is deleted once the push
  service has taken the message, and the push service then keeps it for a device
  that is offline. See `Hybridsocial.Push.DeliveryWorker`.
  """
  use Ecto.Schema

  import Ecto.Query

  alias Hybridsocial.{Config, Repo}
  alias Hybridsocial.Federation.HTTPSignature
  alias Hybridsocial.Notifications.{Delivery, DeliveryResolver}
  alias Hybridsocial.Push.{DeliveryWorker, Subscription, Vapid, WebPush}

  require Logger

  # Seconds to wait after each failed attempt; one more attempt than waits.
  @backoff {30, 120, 600, 3600, 14_400}
  @max_attempts tuple_size(@backoff) + 1
  @max_wait 86_400
  # Longer than one attempt can take: a row not settled by then was cut off.
  @lease_seconds 120

  @urgent_types ~w(direct_message mention)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "push_deliveries" do
    field :payload, :string
    field :urgency, :string
    field :attempts, :integer, default: 0
    field :run_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
    belongs_to :subscription, Subscription
  end

  @doc "Whether this server sends push notifications at all."
  def enabled?, do: Vapid.public_key() not in [nil, ""] and listed?()

  defp listed?, do: Delivery.Push in DeliveryResolver.enabled_channels()

  @doc "The administrator's switch."
  def switched_on?, do: Config.get("push_enabled", true) != false

  @doc "Queues a push for every device of the account. Returns how many."
  def send_to_user(identity_id, payload) when is_map(payload) do
    now = DateTime.utc_now()

    # One statement, as a device may sign out in between.
    rows =
      from s in Subscription,
        where: s.identity_id == ^identity_id,
        select: %{
          id: fragment("gen_random_uuid()"),
          subscription_id: s.id,
          payload: type(^Jason.encode!(payload), :string),
          urgency: type(^urgency(payload), :string),
          run_at: type(^now, :utc_datetime_usec),
          inserted_at: type(^now, :utc_datetime_usec)
        }

    {count, _} = Repo.insert_all(__MODULE__, rows)
    if count > 0, do: DeliveryWorker.wake()
    {:ok, count}
  end

  defp urgency(%{data: %{type: type}}) when type in @urgent_types, do: "high"
  defp urgency(_payload), do: "normal"

  @doc """
  Sends a push to every device of the account now, without the queue, and says
  how each went: `"accepted"`, `"removed"` (the address is dead) or `"failed"`.
  """
  def send_test(identity_id, payload) do
    json = Jason.encode!(payload)

    Repo.all(from s in Subscription, where: s.identity_id == ^identity_id)
    |> Task.async_stream(&{&1, attempt(&1, json, "high")},
      max_concurrency: 5,
      timeout: @lease_seconds * 1000
    )
    |> Enum.map(fn {:ok, {subscription, result}} ->
      {status, detail} =
        case result do
          :sent -> {"accepted", nil}
          :gone -> {"removed", nil}
          {_, _, reason} -> {"failed", reason}
        end

      if result == :gone, do: remove(subscription)
      %{service: host(subscription), status: status, detail: detail}
    end)
  end

  @doc "Takes up to `limit` pushes to send now, oldest first."
  def claim(limit) do
    now = DateTime.utc_now()

    ids =
      from(d in __MODULE__,
        where: d.run_at <= ^now and d.attempts < @max_attempts,
        order_by: d.run_at,
        limit: ^limit,
        lock: "FOR UPDATE SKIP LOCKED",
        select: d.id
      )

    {_count, rows} =
      from(d in __MODULE__, where: d.id in subquery(ids), select: d)
      |> Repo.update_all(
        set: [run_at: DateTime.add(now, @lease_seconds, :second)],
        inc: [attempts: 1]
      )

    rows
  end

  @doc "Deletes what was cut off during its last attempt."
  def sweep do
    now = DateTime.utc_now()

    Repo.delete_all(from d in __MODULE__, where: d.attempts >= @max_attempts and d.run_at <= ^now)
  end

  def process(%__MODULE__{} = delivery) do
    subscription = Repo.get(Subscription, delivery.subscription_id)

    # Turned off since it was queued, or the device signed out.
    if subscription && enabled?() do
      subscription
      |> attempt(delivery.payload, delivery.urgency)
      |> settle(delivery, subscription)
    else
      discard(delivery)
    end
  end

  defp settle(:sent, delivery, _subscription), do: discard(delivery)
  # Takes the pushes waiting for it along.
  defp settle(:gone, _delivery, subscription), do: remove(subscription)

  defp settle({:retry, wait, reason}, %{attempts: attempts} = delivery, subscription)
       when attempts < @max_attempts do
    seconds = @backoff |> elem(attempts - 1) |> max(wait) |> min(@max_wait)
    run_at = DateTime.add(DateTime.utc_now(), seconds, :second)
    Logger.info("Push to #{host(subscription)} failed (#{reason}), again in #{seconds}s")
    Repo.update_all(from(d in __MODULE__, where: d.id == ^delivery.id), set: [run_at: run_at])
  end

  defp settle({_retry_or_refused, _wait, reason}, delivery, subscription) do
    Logger.warning("Push to #{host(subscription)} given up: #{reason}")
    discard(delivery)
  end

  defp discard(delivery),
    do: Repo.delete_all(from d in __MODULE__, where: d.id == ^delivery.id)

  # Not `Repo.delete`, which raises when another push already removed it.
  defp remove(subscription),
    do: Repo.delete_all(from s in Subscription, where: s.id == ^subscription.id)

  # The address itself is a secret: whoever has it can push to the device.
  defp host(subscription), do: URI.parse(subscription.endpoint).host

  defp attempt(subscription, json, urgency) do
    # Saved before keys were checked, so nothing can be encrypted for it.
    if Subscription.valid_keys?(subscription.key_p256dh, subscription.key_auth),
      do: subscription |> post(json, urgency) |> outcome(),
      else: :gone
  end

  defp post(subscription, json, urgency) do
    sub = %{
      endpoint: subscription.endpoint,
      keys: %{p256dh: subscription.key_p256dh, auth: subscription.key_auth}
    }

    vapid = %{
      subject: contact(),
      public_key: Vapid.public_key(),
      private_key: Vapid.private_key()
    }

    WebPush.send_web_push(json, sub, vapid, urgency)
  end

  # Apple refuses an address like admin@localhost.
  defp contact do
    case Config.get("contact_email") do
      email when is_binary(email) and email != "" -> "mailto:#{email}"
      _ -> HybridsocialWeb.Endpoint.url()
    end
  end

  defp outcome({:ok, %{status_code: status}}) when status in 200..299, do: :sent
  defp outcome({:ok, %{status_code: status}}) when status in [404, 410], do: :gone

  defp outcome({:ok, %{status_code: status} = response})
       when status in [408, 429] or status >= 500,
       do: {:retry, retry_after(response.headers), "HTTP #{status}"}

  defp outcome({:ok, %{status_code: status}}), do: {:refused, 0, "HTTP #{status}"}
  defp outcome({:error, %{reason: reason}}), do: {:retry, 0, inspect(reason)}

  # Seconds, or a date.
  defp retry_after(headers) do
    value =
      Enum.find_value(headers, "", fn {k, v} -> String.downcase(k) == "retry-after" && v end)

    with :error <- Integer.parse(value),
         {:ok, date} <- HTTPSignature.parse_http_date(value) do
      DateTime.diff(date, DateTime.utc_now())
    else
      {seconds, _rest} -> seconds
      :error -> 0
    end
  end
end
