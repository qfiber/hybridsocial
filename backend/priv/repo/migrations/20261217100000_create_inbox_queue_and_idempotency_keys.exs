defmodule Hybridsocial.Repo.Migrations.CreateInboxQueueAndIdempotencyKeys do
  use Ecto.Migration

  def change do
    create table(:federation_inbox) do
      # JSON text, not jsonb: jsonb refuses some strings that peers may send.
      add :body, :text, null: false
      add :key_id, :text
      add :sender, :text, null: false
      add :attempts, :integer, null: false, default: 0
      add :running, :boolean, null: false, default: false
      add :run_at, :utc_datetime_usec, null: false
    end

    # A hash, as both parts of `sender` are URLs of any length.
    create index(:federation_inbox, ["md5(sender)", :id], name: :federation_inbox_sender_index)

    create table(:idempotency_keys, primary_key: false) do
      add :identity_id, references(:identities, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :key_hash, :string, primary_key: true
      add :resource_id, :binary_id
      add :claimed_at, :utc_datetime_usec, null: false
    end

    create index(:idempotency_keys, [:claimed_at])
  end
end
