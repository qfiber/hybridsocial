defmodule Hybridsocial.Repo.Migrations.CreatePushDeliveries do
  use Ecto.Migration

  def change do
    # Push services choose their own addresses, and some are longer than 255.
    alter table(:push_subscriptions) do
      modify :endpoint, :text, from: :string
    end

    create table(:push_deliveries, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :subscription_id,
          references(:push_subscriptions, type: :binary_id, on_delete: :delete_all),
          null: false

      add :payload, :text, null: false
      add :urgency, :string, null: false
      add :attempts, :integer, null: false, default: 0
      add :run_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:push_deliveries, [:subscription_id])
    create index(:push_deliveries, [:run_at])
  end
end
