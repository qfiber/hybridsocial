defmodule Hybridsocial.Media.PurgeWorkerTest do
  use Hybridsocial.DataCase, async: true

  alias Hybridsocial.Media.{MediaFile, PurgeWorker}
  alias Hybridsocial.Social.{Posts, Reaction}

  test "purges an image its author also reacted to, along with that reaction" do
    user = create_user("purger", "purger@example.com")
    {:ok, post} = Posts.create_post(user.id, %{"content" => "pics", "visibility" => "public"})

    media =
      Repo.insert!(%MediaFile{
        identity_id: user.id,
        post_id: post.id,
        content_type: "image/png",
        file_size: 1,
        deleted_at: DateTime.add(DateTime.utc_now(), -30 * 86_400)
      })

    on_post = Repo.insert!(%Reaction{post_id: post.id, identity_id: user.id, type: "like"})

    Repo.insert!(%Reaction{
      post_id: post.id,
      identity_id: user.id,
      type: "love",
      target_media_id: media.id
    })

    assert PurgeWorker.purge_expired() == 1
    refute Repo.get(MediaFile, media.id)
    assert [%{id: id}] = Repo.all(Reaction)
    assert id == on_post.id
  end
end
