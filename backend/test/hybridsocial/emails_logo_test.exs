defmodule Hybridsocial.EmailsLogoTest do
  # Not async: Config.Store and the background task need the shared connection.
  use Hybridsocial.DataCase, async: false

  import ExUnit.CaptureLog

  test "an SVG logo is fetched in the background to make a PNG of it, once" do
    start_supervised!(Hybridsocial.Config.Store)
    Hybridsocial.Cache.delete("email_logo_selfheal")
    on_exit(fn -> Hybridsocial.Cache.delete("email_logo_selfheal") end)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    Hybridsocial.Config.set("theme_logo_url", "http://127.0.0.1:#{port}/logo.svg")

    identity = create_user("logo_user", "logo@example.com")
    user = Repo.get_by!(Hybridsocial.Accounts.User, identity_id: identity.id)
    user = Repo.preload(user, :identity)

    capture_log(fn ->
      Hybridsocial.Emails.account_approved_email(user)
      Hybridsocial.Emails.account_approved_email(user)

      assert {:ok, socket} = :gen_tcp.accept(listener, 2_000)
      assert {:ok, "GET /logo.svg" <> _} = :gen_tcp.recv(socket, 0, 2_000)
      assert :gen_tcp.accept(listener, 200) == {:error, :timeout}

      :gen_tcp.send(socket, "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n")
      Process.sleep(100)
    end)
  end
end
