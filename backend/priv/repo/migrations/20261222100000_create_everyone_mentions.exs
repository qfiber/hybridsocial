defmodule Hybridsocial.Repo.Migrations.CreateEveryoneMentions do
  use Ecto.Migration

  def change do
    create table(:everyone_mentions, primary_key: false) do
      add :post_id, references(:posts, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :identity_id, references(:identities, type: :binary_id, on_delete: :delete_all),
        null: false

      add :attempts, :integer, null: false, default: 0
      add :run_at, :utc_datetime_usec, null: false
      add :done_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:everyone_mentions, [:identity_id, :inserted_at])
    create index(:everyone_mentions, [:run_at], where: "done_at IS NULL")
  end
end
