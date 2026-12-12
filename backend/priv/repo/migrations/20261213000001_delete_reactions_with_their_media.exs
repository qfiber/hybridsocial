defmodule Hybridsocial.Repo.Migrations.DeleteReactionsWithTheirMedia do
  use Ecto.Migration

  # A reaction on one image of a post goes with that image. Nilifying it turned
  # it into a second post-level reaction, which `reactions_post_user_media_unique`
  # rejects, so the image could never be deleted and the media purge stalled.
  def change do
    alter table(:reactions) do
      modify :target_media_id,
             references(:media, type: :binary_id, on_delete: :delete_all),
             from: references(:media, type: :binary_id, on_delete: :nilify_all)
    end
  end
end
