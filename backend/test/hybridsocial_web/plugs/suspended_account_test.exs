defmodule HybridsocialWeb.Plugs.SuspendedAccountTest do
  use HybridsocialWeb.ConnCase, async: false

  alias Hybridsocial.{Accounts, Auth, Repo}

  setup do
    user = create_user("suspme", "suspme@test.com")
    {:ok, tokens} = Auth.login("suspme@test.com", valid_password())
    {:ok, user: user, tokens: tokens}
  end

  defp me(conn, tokens) do
    conn
    |> put_req_header("authorization", "Bearer #{tokens.access_token}")
    |> get("/api/v1/auth/me")
  end

  test "suspending cuts off a signed-in account, lifting it restores access", ctx do
    assert ctx.conn |> me(ctx.tokens) |> json_response(200)

    {:ok, suspended} = Accounts.suspend_identity(ctx.user)
    assert ctx.conn |> me(ctx.tokens) |> json_response(401)
    assert {:error, :invalid_refresh_token} = Auth.refresh(ctx.tokens.refresh_token)

    params = %{"token" => ctx.tokens.access_token}
    assert :error = HybridsocialWeb.UserSocket.connect(params, %Phoenix.Socket{}, %{})

    {:ok, _} = Accounts.unsuspend_identity(suspended)
    assert ctx.conn |> me(ctx.tokens) |> json_response(200)
    assert {:ok, _} = Auth.refresh(ctx.tokens.refresh_token)
  end

  test "open live connections are closed, for subaccounts too", %{user: user} do
    child = create_user("suspchild")
    child |> Ecto.Changeset.change(parent_identity_id: user.id) |> Repo.update!()

    for id <- [user.id, child.id] do
      Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "session:#{id}")
      HybridsocialWeb.Endpoint.subscribe("user_socket:#{id}")
    end

    {:ok, _} = Accounts.suspend_identity(user)

    for id <- [user.id, child.id] do
      topic = "user_socket:#{id}"
      assert_receive :account_suspended
      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
    end
  end

  test "a running event stream ends", %{conn: conn, user: user, tokens: tokens} do
    stream =
      Task.async(fn ->
        conn
        |> put_req_header("authorization", "Bearer #{tokens.access_token}")
        |> get("/api/v1/streaming/user")
      end)

    refute Task.yield(stream, 500)
    {:ok, _} = Accounts.suspend_identity(user)
    assert Task.await(stream, 2_000).status == 200
  end
end
