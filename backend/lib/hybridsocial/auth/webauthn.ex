defmodule Hybridsocial.Auth.Webauthn do
  @moduledoc """
  WebAuthn/FIDO2 support for security key registration and authentication.

  Flow:
  1. Server generates a challenge (random bytes)
  2. Client calls navigator.credentials.create() or .get() with the challenge
  3. Client sends the response back to server
  4. Server verifies and stores/validates the credential

  Both responses are verified with `wax_`. The public key is stored as base64url
  SubjectPublicKeyInfo, which is also what the browser itself reported for keys
  registered before we verified anything, so those keep working.
  """

  import Ecto.Query
  alias Hybridsocial.Accounts.User
  alias Hybridsocial.Repo
  alias Hybridsocial.Auth.WebauthnCredential

  # 5 minutes
  @challenge_ttl 300

  @doc "Generate a registration challenge for a user."
  def registration_challenge(identity_id) do
    challenge = new_challenge(identity_id)
    rp_id = URI.parse(HybridsocialWeb.Endpoint.url()).host
    rp_name = Hybridsocial.Config.get("instance_name", "HybridSocial")

    %{
      challenge: challenge,
      rp: %{id: rp_id, name: rp_name},
      user: %{
        id: Base.url_encode64(identity_id, padding: false),
        name: identity_id,
        displayName: identity_id
      },
      pubKeyCredParams: [
        # ES256
        %{type: "public-key", alg: -7},
        # RS256
        %{type: "public-key", alg: -257}
      ],
      timeout: @challenge_ttl * 1000,
      attestation: "none",
      authenticatorSelection: %{
        userVerification: "preferred",
        residentKey: "preferred"
      }
    }
  end

  @doc "Verify and store a registration response."
  def verify_registration(identity_id, params) do
    with %{"attestationObject" => attestation, "clientDataJSON" => client_data} <-
           params["response"],
         {:ok, attestation} <- decode64(attestation, &Base.decode64/1),
         {:ok, client_data} <- decode64(client_data, &Base.decode64/1),
         {:ok, challenge, made_at} <- read_challenge(identity_id, client_data),
         {:ok, {auth_data, _attestation_result}} <-
           Wax.register(
             attestation,
             client_data,
             Wax.new_registration_challenge(wax_opts(challenge))
           ),
         :ok <- spend_challenge(identity_id, made_at) do
      credential = auth_data.attested_credential_data

      %WebauthnCredential{}
      |> WebauthnCredential.changeset(%{
        identity_id: identity_id,
        credential_id: Base.url_encode64(credential.credential_id, padding: false),
        public_key: encode_public_key(credential.credential_public_key),
        sign_count: auth_data.sign_count,
        name: params["name"] || "Security Key"
      })
      |> Repo.insert()
    else
      {:error, :challenge_expired} -> {:error, :challenge_expired}
      _ -> {:error, :invalid_response}
    end
  end

  @doc "Generate an authentication challenge."
  def authentication_challenge(identity_id) do
    ids = Enum.map(list_credentials(identity_id), & &1.credential_id)
    request_options(new_challenge(identity_id), ids)
  end

  @doc """
  What an address without a passkey is answered at sign-in: the same shape, with
  a made-up key that stays the same for the address, as a real one would.
  """
  def decoy_challenge(email) do
    id =
      email |> Hybridsocial.Crypto.blind_index("webauthn.decoy") |> Base.decode16!(case: :lower)

    request_options(new_challenge(Ecto.UUID.generate()), [Base.url_encode64(id, padding: false)])
  end

  defp request_options(challenge, credential_ids) do
    %{
      challenge: challenge,
      rpId: URI.parse(HybridsocialWeb.Endpoint.url()).host,
      timeout: @challenge_ttl * 1000,
      userVerification: "preferred",
      allowCredentials: Enum.map(credential_ids, &%{type: "public-key", id: &1})
    }
  end

  @doc """
  Verify an authentication response: `credential_id`, `authenticator_data`,
  `client_data_json` and `signature`, all base64url.
  """
  def verify_authentication(identity_id, params) do
    with {:ok, cred} <- get_credential(identity_id, params["credential_id"]),
         {:ok, auth_data_bin} <- decode64(params["authenticator_data"], &url_decode64/1),
         {:ok, client_data} <- decode64(params["client_data_json"], &url_decode64/1),
         {:ok, challenge, made_at} <- read_challenge(identity_id, client_data),
         {:ok, signature} <- decode64(params["signature"], &url_decode64/1),
         {:ok, public_key} <- decode_public_key(cred.public_key),
         {:ok, auth_data} <-
           Wax.authenticate(
             cred.credential_id,
             auth_data_bin,
             signature,
             client_data,
             Wax.new_authentication_challenge(wax_opts(challenge)),
             [{cred.credential_id, public_key}]
           ),
         :ok <- spend_challenge(identity_id, made_at) do
      # The count is recorded, not enforced: synced passkeys always send 0, and
      # older rows hold counts we made up.
      cred
      |> Ecto.Changeset.change(
        sign_count: auth_data.sign_count,
        last_used_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
      )
      |> Repo.update()
    else
      {:error, reason} when reason in [:challenge_expired, :credential_not_found] ->
        {:error, reason}

      _ ->
        {:error, :invalid_response}
    end
  end

  defp get_credential(identity_id, credential_id) when is_binary(credential_id) do
    case Repo.get_by(WebauthnCredential, credential_id: credential_id, identity_id: identity_id) do
      nil -> {:error, :credential_not_found}
      cred -> {:ok, cred}
    end
  end

  defp get_credential(_identity_id, _credential_id), do: {:error, :credential_not_found}

  @doc "List all credentials for a user."
  def list_credentials(identity_id) do
    WebauthnCredential
    |> where([c], c.identity_id == ^identity_id)
    |> order_by([c], desc: c.inserted_at)
    |> Repo.all()
  end

  @doc "Delete a credential."
  def delete_credential(credential_id, identity_id) do
    case Repo.get_by(WebauthnCredential, id: credential_id, identity_id: identity_id) do
      nil -> {:error, :not_found}
      cred -> Repo.delete(cred)
    end
  end

  @doc "Check if user has any security keys registered."
  def has_credentials?(identity_id) do
    WebauthnCredential
    |> where([c], c.identity_id == ^identity_id)
    |> Repo.exists?()
  end

  # --- Verification helpers ---

  defp wax_opts(challenge) do
    [
      bytes: Base.url_decode64!(challenge, padding: false),
      rp_id: URI.parse(HybridsocialWeb.Endpoint.url()).host,
      # The website can run on an origin of its own (FRONTEND_URL).
      origin: [
        HybridsocialWeb.Endpoint.url() | Application.get_env(:hybridsocial, :cors_origins, [])
      ]
    ]
  end

  defp decode64(value, decoder) when is_binary(value), do: decoder.(value)
  defp decode64(_value, _decoder), do: :error

  defp url_decode64(value), do: Base.url_decode64(value, padding: false)

  defp encode_public_key(cose_key) do
    {:SubjectPublicKeyInfo, der, :not_encrypted} =
      :public_key.pem_entry_encode(
        :SubjectPublicKeyInfo,
        Wax.CoseKey.to_erlang_public_key(cose_key)
      )

    Base.url_encode64(der, padding: false)
  end

  # Back to the COSE form Wax wants, for the two algorithms we offer at registration.
  defp decode_public_key(encoded) do
    with {:ok, der} <- url_decode64(encoded) do
      case :public_key.pem_entry_decode({:SubjectPublicKeyInfo, der, :not_encrypted}) do
        {{:ECPoint, <<4, x::binary-size(32), y::binary-size(32)>>}, _curve} ->
          {:ok, %{1 => 2, 3 => -7, -1 => 1, -2 => x, -3 => y}}

        {:RSAPublicKey, n, e} ->
          {:ok,
           %{
             1 => 3,
             3 => -257,
             -1 => :binary.encode_unsigned(n),
             -2 => :binary.encode_unsigned(e)
           }}

        _ ->
          :error
      end
    end
  rescue
    # Not a key at all. The row came from the client once.
    _ -> :error
  end

  # --- Challenges ---

  # A challenge is an encrypted token, so nothing has to be stored to recognise
  # it and it works while Valkey is away. Encrypted, as sign-in hands one to
  # anybody and it holds the account's id.
  @salt "webauthn challenge"

  defp new_challenge(identity_id) do
    HybridsocialWeb.Endpoint
    |> Phoenix.Token.encrypt(@salt, {identity_id, System.system_time(:microsecond)})
    |> Base.url_encode64(padding: false)
  end

  defp read_challenge(identity_id, client_data) do
    with {:ok, %{"challenge" => challenge}} when is_binary(challenge) <-
           Jason.decode(client_data),
         {:ok, token} <- url_decode64(challenge),
         {:ok, {^identity_id, made_at}} <-
           Phoenix.Token.decrypt(HybridsocialWeb.Endpoint, @salt, token, max_age: @challenge_ttl) do
      {:ok, challenge, made_at}
    else
      {:error, :expired} -> {:error, :challenge_expired}
      _ -> {:error, :invalid_response}
    end
  end

  # Each challenge is good for one use, and no older one works after it.
  defp spend_challenge(identity_id, made_at) do
    {count, _} =
      User
      |> where([u], u.identity_id == ^identity_id)
      |> where([u], is_nil(u.webauthn_last_challenge) or u.webauthn_last_challenge < ^made_at)
      |> Repo.update_all(set: [webauthn_last_challenge: made_at])

    if count == 1, do: :ok, else: {:error, :challenge_expired}
  end
end
