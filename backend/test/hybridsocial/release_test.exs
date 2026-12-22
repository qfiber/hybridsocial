defmodule Hybridsocial.ReleaseTest do
  use Hybridsocial.DataCase, async: true

  import ExUnit.CaptureIO

  alias Hybridsocial.{Accounts, Release, Repo}
  alias Hybridsocial.Auth.RBAC

  test "create_owner makes one account that can sign in and owns the server" do
    output = capture_io(fn -> Release.create_owner("first", "first@example.com") end)
    assert [_, password] = Regex.run(~r/Password: (\S+)/, output)

    assert {:ok, user} = Accounts.authenticate_user("first@example.com", password)
    assert user.confirmed_at
    assert RBAC.owner_exists?()

    assert capture_io(fn -> Release.create_owner("second", "second@example.com") end) =~
             "already has an owner"

    refute Repo.get_by(Accounts.Identity, handle: "second")
  end

  test "create_owner says what is wrong, and leaves nothing behind" do
    output = capture_io(fn -> Release.create_owner("not valid", "first@example.com") end)
    assert output =~ "ERROR: handle"
    refute RBAC.owner_exists?()
    refute Repo.exists?(Accounts.User)
  end
end
