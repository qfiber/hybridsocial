defmodule Hybridsocial.Repo.Migrations.AddWebauthnLastChallengeToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :webauthn_last_challenge, :bigint
    end
  end
end
