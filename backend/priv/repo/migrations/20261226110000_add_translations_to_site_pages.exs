defmodule Hybridsocial.Repo.Migrations.AddTranslationsToSitePages do
  use Ecto.Migration

  def change do
    alter table(:site_pages) do
      add :translations, :map, null: false, default: %{}
    end
  end
end
