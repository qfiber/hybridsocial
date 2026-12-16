defmodule HybridsocialWeb.Plugs.IdempotencyTest do
  use HybridsocialWeb.ConnCase, async: true

  import Ecto.Query, only: [where: 2]

  alias Hybridsocial.{Idempotency, Messaging, Repo}
  alias Hybridsocial.Social.{Post, Posts}

  setup %{conn: conn} do
    me = create_trusted_user("idem", "idem@test.com")
    %{me: me, conn: auth_conn(conn, me)}
  end

  defp send_with(conn, key, path, body, status) do
    conn |> put_req_header("idempotency-key", key) |> post(path, body) |> json_response(status)
  end

  defp status(conn, key, content, status \\ 201),
    do: send_with(conn, key, "/api/v1/statuses", %{"content" => content}, status)

  test "a repeated post is created once", %{conn: conn, me: me} do
    first = status(conn, "a", "hello")
    assert status(conn, "a", "hello")["id"] == first["id"]
    assert status(conn, "b", "hello")["id"] != first["id"]
    assert Repo.aggregate(where(Post, identity_id: ^me.id), :count) == 2

    # The key is the account's own.
    other = auth_conn(build_conn(), create_trusted_user("idemo", "idemo@test.com"))
    assert status(other, "a", "hello")["id"] != first["id"]

    # One deleted since must not come back.
    {:ok, _} = Posts.delete_post(first["id"], me.id)
    assert status(conn, "a", "hello", 410)
  end

  test "a refused post can be corrected and sent with the same key", %{conn: conn} do
    status(conn, "c", "", 422)
    assert status(conn, "c", "now with text")["id"]
  end

  test "two at once create one", %{conn: conn, me: me} do
    ids =
      1..4
      |> Task.async_stream(fn _ -> status(conn, "d", "at once")["id"] end, timeout: 20_000)
      |> Enum.map(fn {:ok, id} -> id end)

    assert [_one] = Enum.uniq(ids)
    assert Repo.aggregate(where(Post, identity_id: ^me.id), :count) == 1
  end

  test "a repeated message is sent once", %{conn: conn, me: me} do
    other = create_trusted_user("idemr", "idemr@test.com")
    {:ok, conversation} = Messaging.find_or_create_direct(me.id, other.id)
    path = "/api/v1/conversations/#{conversation.id}/messages"

    first = send_with(conn, "a", path, %{"content" => "psst"}, 201)
    again = send_with(conn, "a", path, %{"content" => "psst"}, 201)
    assert {again["id"], again["content"]} == {first["id"], "psst"}
    assert {:ok, [_one]} = Messaging.get_messages(conversation.id, me.id)
  end

  test "an abandoned key can be used again, an old one is forgotten", %{me: me} do
    age = fn seconds ->
      at = DateTime.add(DateTime.utc_now(), -seconds)
      Repo.update_all(where(Idempotency, identity_id: ^me.id), set: [claimed_at: at])
    end

    assert Idempotency.claim(me.id, "k") == :new
    assert Idempotency.claim(me.id, "k") == :busy
    age.(61)
    assert Idempotency.claim(me.id, "k") == :new

    id = Ecto.UUID.generate()
    Idempotency.finish(me.id, "k", id)
    age.(6 * 86_400)
    Idempotency.cleanup_expired()
    assert Idempotency.claim(me.id, "k") == {:done, id}
    age.(8 * 86_400)
    Idempotency.cleanup_expired()
    assert Idempotency.claim(me.id, "k") == :new
  end

  test "clients can tell that it works", %{conn: conn} do
    for compat <- ~w(native mastodon) do
      info = conn |> put_req_header("x-api-compat", compat) |> get("/api/v1/instance")
      assert json_response(info, 200)["configuration"]["idempotency_keys"]["max_age"] == 604_800
    end
  end
end
