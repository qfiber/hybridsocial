defmodule HybridsocialWeb.Api.V1.WebauthnLoginTest do
  @moduledoc "Drives registration and login with a software security key."
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Auth.Webauthn
  alias Hybridsocial.Auth.WebauthnCredential
  alias Hybridsocial.Repo

  @email "passkey@test.com"

  setup do
    identity = create_user("passkeyuser", @email)
    {public, private} = :crypto.generate_key(:ecdh, :secp256r1)
    key = %{id: :crypto.strong_rand_bytes(16), public: public, private: private}
    %{identity: identity, key: key}
  end

  defp b64url(bin), do: Base.url_encode64(bin, padding: false)
  defp bytes(bin), do: %CBOR.Tag{tag: :bytes, value: bin}

  defp client_data(type, challenge, origin \\ HybridsocialWeb.Endpoint.url()) do
    Jason.encode!(%{type: type, challenge: challenge, origin: origin})
  end

  # `flags`: user present (1), plus attested credential data (0x40) when registering.
  defp auth_data(flags, count, rest \\ "") do
    host = URI.parse(HybridsocialWeb.Endpoint.url()).host
    :crypto.hash(:sha256, host) <> <<flags, count::32>> <> rest
  end

  defp register(identity, key) do
    %{challenge: challenge} = Webauthn.registration_challenge(identity.id)
    <<4, x::binary-size(32), y::binary-size(32)>> = key.public
    cose = CBOR.encode(%{1 => 2, 3 => -7, -1 => 1, -2 => bytes(x), -3 => bytes(y)})
    credential = <<0::128, byte_size(key.id)::16>> <> key.id <> cose

    attestation =
      CBOR.encode(%{
        "fmt" => "none",
        "attStmt" => %{},
        "authData" => bytes(auth_data(0x41, 0, credential))
      })

    Webauthn.verify_registration(identity.id, %{
      "response" => %{
        "attestationObject" => Base.encode64(attestation),
        "clientDataJSON" => Base.encode64(client_data("webauthn.create", challenge))
      }
    })
  end

  defp login_challenge(conn) do
    conn
    |> post("/api/v1/auth/webauthn/login/challenge", %{"email" => @email})
    |> json_response(200)
    |> Map.fetch!("challenge")
  end

  defp assertion(key, client_data) do
    auth_data = auth_data(1, 7)
    signed = auth_data <> :crypto.hash(:sha256, client_data)

    %{
      "email" => @email,
      "credential_id" => b64url(key.id),
      "authenticator_data" => b64url(auth_data),
      "client_data_json" => b64url(client_data),
      "signature" => b64url(:crypto.sign(:ecdsa, :sha256, signed, [key.private, :secp256r1]))
    }
  end

  defp login(conn, params), do: post(conn, "/api/v1/auth/webauthn/login/verify", params)

  test "a registered key signs in", %{conn: conn, identity: identity, key: key} do
    assert {:ok, cred} = register(identity, key)
    assert cred.credential_id == b64url(key.id)

    params = assertion(key, client_data("webauthn.get", login_challenge(conn)))
    assert %{"access_token" => _} = conn |> login(params) |> json_response(200)
    assert Repo.get(WebauthnCredential, cred.id).sign_count == 7

    # The challenge is spent.
    assert conn |> login(params) |> json_response(401)
  end

  test "the password alone no longer signs in once there is a key", ctx do
    params = %{"email" => @email, "password" => valid_password()}

    assert %{"access_token" => _} =
             ctx.conn |> post("/api/v1/auth/login", params) |> json_response(200)

    {:ok, _} = register(ctx.identity, ctx.key)
    answer = ctx.conn |> post("/api/v1/auth/login", params) |> json_response(200)
    assert answer["methods"] == ["security_key"]
    refute answer["access_token"]

    # The key signs in under the handle too, as the password form takes either.
    for name <- ["passkeyuser", @email] do
      %{"challenge" => challenge} =
        ctx.conn
        |> post("/api/v1/auth/webauthn/login/challenge", %{"email" => name})
        |> json_response(200)

      key = assertion(ctx.key, client_data("webauthn.get", challenge))
      assert ctx.conn |> login(%{key | "email" => name}) |> json_response(200)
    end

    # Staff can let in someone who lost the key.
    {:ok, _} = Hybridsocial.Accounts.admin_disable_2fa(ctx.identity.id)

    assert %{"access_token" => _} =
             ctx.conn |> post("/api/v1/auth/login", params) |> json_response(200)
  end

  test "a challenge is for one account and one use, and older ones end with it", ctx do
    {:ok, _} = register(ctx.identity, ctx.key)
    older = login_challenge(ctx.conn)
    newer = login_challenge(ctx.conn)
    foreign = Webauthn.authentication_challenge(create_user("otherkey").id).challenge

    try_key = fn challenge ->
      login(ctx.conn, assertion(ctx.key, client_data("webauthn.get", challenge))).status
    end

    assert try_key.(foreign) == 401
    assert try_key.(newer) == 200
    assert try_key.(newer) == 401
    assert try_key.(older) == 401
    refute Base.url_decode64!(newer, padding: false) =~ ctx.identity.id
  end

  test "knowing the credential id is not enough", %{conn: conn, identity: identity, key: key} do
    {:ok, _} = register(identity, key)

    login_challenge(conn)
    bare = %{"email" => @email, "credential_id" => b64url(key.id), "sign_count" => 1}
    assert conn |> login(bare) |> json_response(401)

    {_, other_private} = :crypto.generate_key(:ecdh, :secp256r1)
    data = client_data("webauthn.get", login_challenge(conn))
    assert conn |> login(assertion(%{key | private: other_private}, data)) |> json_response(401)
  end

  test "refuses another challenge or another site", %{conn: conn, identity: identity, key: key} do
    {:ok, _} = register(identity, key)

    login_challenge(conn)
    data = client_data("webauthn.get", b64url(:crypto.strong_rand_bytes(32)))
    assert conn |> login(assertion(key, data)) |> json_response(401)

    data = client_data("webauthn.get", login_challenge(conn), "https://phish.example")
    assert conn |> login(assertion(key, data)) |> json_response(401)
  end

  test "a suspended account can't sign in with its key", %{
    conn: conn,
    identity: identity,
    key: key
  } do
    {:ok, _} = register(identity, key)

    Identity
    |> Repo.get!(identity.id)
    |> Ecto.Changeset.change(is_suspended: true)
    |> Repo.update!()

    data = client_data("webauthn.get", login_challenge(conn))
    assert conn |> login(assertion(key, data)) |> json_response(401)
  end

  test "keys stored before verification existed keep working", %{conn: conn, identity: identity} do
    # What the browser's getPublicKey() returned, for both algorithms we offer.
    {ec_public, ec_private} = :crypto.generate_key(:ecdh, :secp256r1)
    ec = {{:ECPoint, ec_public}, {:namedCurve, :pubkey_cert_records.namedCurves(:secp256r1)}}
    rsa = :public_key.generate_key({:rsa, 2048, 65_537})
    rsa_public = {:RSAPublicKey, elem(rsa, 2), elem(rsa, 3)}

    for {public, sign} <- [
          {ec, &:crypto.sign(:ecdsa, :sha256, &1, [ec_private, :secp256r1])},
          {rsa_public, &:public_key.sign(&1, :sha256, rsa)}
        ] do
      {_, spki, _} = :public_key.pem_entry_encode(:SubjectPublicKeyInfo, public)
      id = :crypto.strong_rand_bytes(16)

      Repo.insert!(%WebauthnCredential{
        identity_id: identity.id,
        credential_id: b64url(id),
        public_key: b64url(spki),
        sign_count: 99
      })

      data = client_data("webauthn.get", login_challenge(conn))
      params = assertion(%{id: id, private: ec_private}, data)
      signed = auth_data(1, 7) <> :crypto.hash(:sha256, data)

      assert conn |> login(%{params | "signature" => b64url(sign.(signed))}) |> json_response(200)
    end
  end

  test "registration without a valid response stores nothing", %{identity: identity} do
    Webauthn.registration_challenge(identity.id)

    assert {:error, :invalid_response} =
             Webauthn.verify_registration(identity.id, %{
               "credential_id" => "abc",
               "public_key" => "abc",
               "response" => %{"attestationObject" => "AAAA", "clientDataJSON" => "AAAA"}
             })

    refute Webauthn.has_credentials?(identity.id)
  end
end
