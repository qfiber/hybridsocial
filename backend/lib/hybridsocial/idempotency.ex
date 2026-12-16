defmodule Hybridsocial.Idempotency do
  @moduledoc """
  Remembers what a request with an `Idempotency-Key` created, so that sending it
  again returns that instead of creating a second one. Only the id is kept, as
  the answer may hold a private message.
  """
  use Ecto.Schema
  import Ecto.Query

  alias Hybridsocial.Repo

  # Clients may go on resending for this long.
  @max_age_seconds 7 * 86_400
  # Unfinished after this long, the request died and may be tried again.
  @abandoned_after_seconds 60

  @primary_key false
  schema "idempotency_keys" do
    field :identity_id, :binary_id, primary_key: true
    field :key_hash, :string, primary_key: true
    field :resource_id, :binary_id
    field :claimed_at, :utc_datetime_usec
  end

  def max_age_seconds, do: @max_age_seconds

  @doc """
  `:new` if the caller should go ahead, and then call `finish/3` or `release/2`.
  `{:done, resource_id}` if it was done before, `:busy` if it's being done now.
  """
  def claim(identity_id, key_hash) do
    now = DateTime.utc_now()
    row = %{identity_id: identity_id, key_hash: key_hash, claimed_at: now}

    case Repo.insert_all(__MODULE__, [row], on_conflict: :nothing) do
      {1, _} -> :new
      {0, _} -> existing(identity_id, key_hash, now)
    end
  end

  defp existing(identity_id, key_hash, now) do
    abandoned = DateTime.add(now, -@abandoned_after_seconds, :second)

    case Repo.one(entry(identity_id, key_hash)) do
      %{resource_id: id} when is_binary(id) ->
        {:done, id}

      _ ->
        {taken_over, _} =
          entry(identity_id, key_hash)
          |> where([k], is_nil(k.resource_id) and k.claimed_at < ^abandoned)
          |> Repo.update_all(set: [claimed_at: now])

        if taken_over == 1, do: :new, else: :busy
    end
  end

  def finish(identity_id, key_hash, resource_id),
    do: Repo.update_all(entry(identity_id, key_hash), set: [resource_id: resource_id])

  def release(identity_id, key_hash), do: Repo.delete_all(entry(identity_id, key_hash))

  def cleanup_expired do
    cutoff = DateTime.add(DateTime.utc_now(), -@max_age_seconds, :second)
    Repo.delete_all(from k in __MODULE__, where: k.claimed_at < ^cutoff)
  end

  defp entry(identity_id, key_hash),
    do: from(k in __MODULE__, where: k.identity_id == ^identity_id and k.key_hash == ^key_hash)
end
