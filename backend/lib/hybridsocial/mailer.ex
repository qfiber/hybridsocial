defmodule Hybridsocial.Mailer do
  use Swoosh.Mailer, otp_app: :hybridsocial

  import Swoosh.Email

  @doc "The sender while the admin panel names none: `MAIL_FROM` of the environment."
  def default_from, do: Application.get_env(:hybridsocial, :mail_from, "noreply@localhost")

  def send_test(to) do
    from_address =
      case Hybridsocial.Config.get("email_from_address") do
        address when address in [nil, ""] -> default_from()
        address -> address
      end

    instance_name = Hybridsocial.Config.get("instance_name", "HybridSocial")

    email =
      new()
      |> to(to)
      |> from({instance_name, from_address})
      |> subject("Test email from #{instance_name}")
      |> text_body(
        "This is a test email from #{instance_name}. If you received this, your email configuration is working correctly."
      )

    deliver(email)
  end
end
