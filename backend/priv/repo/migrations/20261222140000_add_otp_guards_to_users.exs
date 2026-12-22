defmodule Hybridsocial.Repo.Migrations.AddOtpGuardsToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :otp_attempts, :integer, null: false, default: 0
      add :otp_attempts_since, :utc_datetime_usec
      add :otp_last_step, :integer
    end
  end
end
