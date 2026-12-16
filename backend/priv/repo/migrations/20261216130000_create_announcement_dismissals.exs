defmodule Hybridsocial.Repo.Migrations.CreateAnnouncementDismissals do
  use Ecto.Migration

  def change do
    create table(:announcement_dismissals, primary_key: false) do
      add :identity_id, references(:identities, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :announcement_id, references(:announcements, type: :binary_id, on_delete: :delete_all),
        primary_key: true
    end

    create index(:announcement_dismissals, [:announcement_id])
  end
end
