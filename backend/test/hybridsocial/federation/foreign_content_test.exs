defmodule Hybridsocial.Federation.ForeignContentTest do
  # One server must not be able to change, or pose as, another server's posts.
  use Hybridsocial.DataCase, async: true

  alias Hybridsocial.{Accounts, Repo, Social}
  alias Hybridsocial.Federation.{HTTPSignature, Inbox}
  alias Hybridsocial.Federation.Validators.CreateValidator

  defp remote(name) do
    url = "https://#{name}.example/users/#{name}"

    {:ok, identity} =
      %Accounts.Identity{}
      |> Ecto.Changeset.change(
        type: "user",
        handle: "#{name}_remote",
        ap_actor_url: url,
        inbox_url: url <> "/inbox"
      )
      |> Repo.insert()

    identity
  end

  defp featured(type, actor, post) do
    Inbox.process(%{
      "id" => "#{actor.ap_actor_url}/act/#{System.unique_integer([:positive])}",
      "type" => type,
      "actor" => actor.ap_actor_url,
      "object" => post.ap_id,
      "target" => "#{actor.ap_actor_url}/collections/featured"
    })
  end

  test "only the author pins or unpins a post" do
    [author, stranger] = Enum.map(["pinauthor", "pinother"], &remote/1)

    post =
      Repo.insert!(%Social.Post{
        identity_id: author.id,
        content: "hi",
        visibility: "public",
        ap_id: "https://pinauthor.example/notes/1"
      })

    assert {:error, _} = featured("Add", stranger, post)
    refute Repo.reload!(post).is_pinned

    assert {:ok, _} = featured("Add", author, post)
    assert {:error, _} = featured("Remove", stranger, post)
    assert Repo.reload!(post).is_pinned
  end

  test "a post without attributedTo can't carry another server's id" do
    create = fn id ->
      CreateValidator.validate(%{
        "id" => "https://bad.example/a/1",
        "type" => "Create",
        "actor" => "https://bad.example/users/x",
        "object" => %{"id" => id, "type" => "Note", "content" => "mine"}
      })
    end

    assert {:error, _} = create.("https://victim.example/notes/9")
    assert {:ok, _} = create.("https://bad.example/notes/9")
  end

  test "an Accept settles the follow it names, not the newest one" do
    followee = remote("popular")
    [first, second] = for handle <- ["acceptone", "accepttwo"], do: local(handle)

    for follower <- [first, second] do
      Repo.insert!(%Social.Follow{
        follower_id: follower.id,
        followee_id: followee.id,
        status: :pending
      })
    end

    assert {:ok, %{follower_id: id}} =
             Inbox.process(%{
               "id" => "https://popular.example/a/1",
               "type" => "Accept",
               "actor" => followee.ap_actor_url,
               "object" => %{
                 "type" => "Follow",
                 "id" => "https://local.example/f/1",
                 "actor" => "#{HybridsocialWeb.Endpoint.url()}/actors/#{first.id}",
                 "object" => followee.ap_actor_url
               }
             })

    assert id == first.id
  end

  test "a malformed Signature header is refused, not a crash" do
    conn = Plug.Test.conn(:post, "/inbox", "{}") |> Plug.Conn.put_req_header("signature", "junk")
    assert {:error, _} = HTTPSignature.verify(conn)
  end

  test "with both digest headers, both must match the body" do
    good = Base.encode64(:crypto.hash(:sha256, "{}"))
    bad = Base.encode64(:crypto.hash(:sha256, "other"))

    check = fn digest, content_digest ->
      Plug.Test.conn(:post, "/inbox", "{}")
      |> Plug.Conn.assign(:raw_body, "{}")
      |> Plug.Conn.put_req_header("digest", "SHA-256=#{digest}")
      |> Plug.Conn.put_req_header("content-digest", "sha-256=:#{content_digest}:")
      |> HybridsocialWeb.Plugs.DigestPlug.call([])
    end

    refute check.(good, good).halted
    assert check.(good, bad).halted
    assert check.(bad, good).halted
  end

  defp local(handle) do
    {:ok, identity} =
      Accounts.register_user(%{
        "handle" => handle,
        "email" => "#{handle}@test.com",
        "password" => "password1234567890",
        "password_confirmation" => "password1234567890"
      })

    identity
  end
end
