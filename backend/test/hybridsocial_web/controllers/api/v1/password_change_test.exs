defmodule HybridsocialWeb.Api.V1.PasswordChangeTest do
  use HybridsocialWeb.ConnCase, async: true

  alias Hybridsocial.{Accounts, Auth}

  @path "/api/v1/auth/password/change"
  @new "another-long-password-1!"

  setup do
    create_user("pwchange", "pwchange@test.com")
    {:ok, here} = Auth.login("pwchange@test.com", valid_password())
    {:ok, elsewhere} = Auth.login("pwchange@test.com", valid_password())
    %{here: signed_in(here), elsewhere: signed_in(elsewhere)}
  end

  defp signed_in(tokens),
    do: put_req_header(build_conn(), "authorization", "Bearer #{tokens.access_token}")

  test "needs the current password, and ends the other sessions", ctx do
    wrong = %{"current_password" => "wrong", "new_password" => @new}
    right = %{"current_password" => valid_password(), "new_password" => @new}

    assert json_response(post(build_conn(), @path, right), 401)
    assert json_response(post(ctx.here, @path, wrong), 403)["error"] == "auth.invalid_password"

    short = %{right | "new_password" => "short"}
    assert json_response(post(ctx.here, @path, short), 422)["details"]["password"]

    assert json_response(post(ctx.here, @path, right), 200)
    assert {:ok, _} = Accounts.authenticate_user("pwchange@test.com", @new)
    assert ctx.here |> get("/api/v1/auth/me") |> json_response(200)
    assert ctx.elsewhere |> get("/api/v1/auth/me") |> json_response(401)
  end

  test "the emailed link still works" do
    user = Accounts.get_user_by_email("pwchange@test.com")

    user
    |> Ecto.Changeset.change(
      reset_token: Accounts.User.hash_token("emailed"),
      reset_token_at: DateTime.utc_now()
    )
    |> Hybridsocial.Repo.update!()

    params = %{"token" => "emailed", "password" => @new, "password_confirmation" => @new}
    assert json_response(post(build_conn(), @path, params), 200)
    assert {:ok, _} = Accounts.authenticate_user("pwchange@test.com", @new)
  end
end
