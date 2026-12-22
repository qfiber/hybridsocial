defmodule Hybridsocial.Push.Subscription do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "push_subscriptions" do
    field :endpoint, :string
    field :key_p256dh, :string
    field :key_auth, :string
    field :user_agent, :string
    belongs_to :identity, Hybridsocial.Accounts.Identity
    timestamps(type: :utc_datetime_usec)
  end

  # The unique index can't hold much more.
  @max_endpoint_bytes 2048

  def changeset(sub, attrs) do
    sub
    |> cast(attrs, [:identity_id, :endpoint, :key_p256dh, :key_auth, :user_agent])
    |> validate_required([:identity_id, :endpoint, :key_p256dh, :key_auth])
    |> validate_length(:endpoint, max: @max_endpoint_bytes, count: :bytes)
    |> validate_change(:endpoint, fn :endpoint, url ->
      case URI.new(url) do
        {:ok, %URI{scheme: "https", host: host, userinfo: nil}} when host not in [nil, ""] -> []
        _ -> [endpoint: "must be an https address"]
      end
    end)
    |> validate_keys()
    |> unique_constraint([:identity_id, :endpoint])
  end

  defp validate_keys(changeset) do
    if valid_keys?(get_field(changeset, :key_p256dh), get_field(changeset, :key_auth)),
      do: changeset,
      else: add_error(changeset, :key_p256dh, "is not a usable key")
  end

  @doc "Whether a message can be encrypted with these keys (RFC 8291)."
  def valid_keys?(p256dh, auth) when is_binary(p256dh) and is_binary(auth) do
    with {:ok, <<4, _::binary-size(64)>> = public} <- Base.url_decode64(p256dh, padding: false),
         {:ok, <<_::binary-size(16)>>} <- Base.url_decode64(auth, padding: false) do
      on_curve?(public)
    else
      _ -> false
    end
  end

  def valid_keys?(_p256dh, _auth), do: false

  defp on_curve?(public) do
    {_, private} = :crypto.generate_key(:ecdh, :prime256v1)
    is_binary(:crypto.compute_key(:ecdh, public, private, :prime256v1))
  rescue
    ErlangError -> false
  end
end
