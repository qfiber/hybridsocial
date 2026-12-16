defmodule HybridsocialWeb.Federation.ForwardedActivityTest do
  @moduledoc "Activities signed by a server other than their author's."
  # async: false, the signature check and the fetch stubs are global.
  use HybridsocialWeb.ConnCase, async: false

  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Federation.HTTPSignature
  alias Hybridsocial.Repo
  alias Hybridsocial.Social.Post

  @author "https://203.0.113.10/users/victim"
  @note_id "https://203.0.113.10/notes/1"
  @relay "https://relay.example/actor"

  setup do
    Application.put_env(:hybridsocial, :federation_signature_check, true)
    Application.put_env(:hybridsocial, :object_resolver_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      Application.put_env(:hybridsocial, :federation_signature_check, false)
      Application.delete_env(:hybridsocial, :object_resolver_req_options)
    end)

    rsa = :public_key.generate_key({:rsa, 2048, 65_537})
    private_pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, rsa)])
    public = {:RSAPublicKey, elem(rsa, 2), elem(rsa, 3)}

    public_pem =
      :public_key.pem_encode([:public_key.pem_entry_encode(:SubjectPublicKeyInfo, public)])

    Hybridsocial.Cache.set("httpsig:key:#{@relay}#main-key", public_pem, 60)

    # Already known, so that nothing goes out to the network for a profile.
    Repo.insert!(%Identity{
      type: "user",
      handle: "fwd_victim",
      display_name: "Victim",
      is_local: false,
      ap_actor_url: @author
    })

    %{private_pem: private_pem}
  end

  defp serve_note(attrs) do
    note =
      Map.merge(
        %{
          "id" => @note_id,
          "type" => "Note",
          "attributedTo" => @author,
          "content" => "<p>the real post</p>",
          "to" => ["https://www.w3.org/ns/activitystreams#Public"],
          "published" => DateTime.to_iso8601(DateTime.utc_now())
        },
        attrs
      )

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/activity+json")
      |> Plug.Conn.send_resp(200, Jason.encode!(note))
    end)
  end

  defp forward(type, object, private_pem) do
    body =
      Jason.encode!(%{
        "id" => "https://203.0.113.10/activities/#{Ecto.UUID.generate()}",
        "type" => type,
        "actor" => @author,
        "object" => object
      })

    url = HybridsocialWeb.Endpoint.url() <> "/inbox"

    headers =
      HTTPSignature.sign(
        %{method: "POST", url: url, body: body},
        private_pem,
        @relay <> "#main-key"
      )

    headers
    |> Enum.reduce(build_conn(), fn
      {"Host", v}, conn -> %{conn | req_headers: [{"host", v} | conn.req_headers]}
      {k, v}, conn -> put_req_header(conn, String.downcase(k), v)
    end)
    |> put_req_header("content-type", "application/activity+json")
    |> post("/inbox", body)
  end

  test "takes the post from its origin, and a forwarded Delete doesn't remove it", ctx do
    serve_note(%{})

    forged = %{
      "id" => @note_id,
      "attributedTo" => @author,
      "type" => "Note",
      "content" => "forged"
    }

    assert json_response(forward("Create", forged, ctx.private_pem), 202)
    assert %Post{content: "the real post"} = Repo.get_by(Post, ap_id: @note_id)

    # Still there at its origin, so nobody deleted it.
    forward("Delete", @note_id, ctx.private_pem)
    assert %Post{deleted_at: nil} = Repo.get_by(Post, ap_id: @note_id)
  end

  test "takes a post that was passed on as just a link", ctx do
    serve_note(%{})
    assert json_response(forward("Create", @note_id, ctx.private_pem), 202)
    assert %Post{content: "the real post"} = Repo.get_by(Post, ap_id: @note_id)
  end

  test "refuses a post whose origin names another author", ctx do
    serve_note(%{"attributedTo" => "https://203.0.113.10/users/mallory"})

    # Accepted for processing; only asking the origin shows that it's forged.
    assert json_response(forward("Create", @note_id, ctx.private_pem), 202)
    refute Repo.get_by(Post, ap_id: @note_id)
  end
end
