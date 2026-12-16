defmodule HybridsocialWeb.Serializers.PostSerializerBatchTest do
  use Hybridsocial.DataCase, async: true

  alias Hybridsocial.Social.{Poll, PollOption, PollVote, Posts}
  alias HybridsocialWeb.Serializers.PostSerializer

  # One of everything that needs a lookup of its own.
  defp posts(n) do
    name = "batch#{n}"
    author = create_user(name)
    viewer = create_user("#{name}v")
    {:ok, group} = Hybridsocial.Groups.create_group(author.id, %{"name" => "#{name}g"})

    {:ok, page} =
      Hybridsocial.Pages.create_page(author.id, %{"handle" => "#{name}p", "display_name" => name})

    post = fn attrs ->
      attrs = Map.merge(%{"content" => "hi ##{name} :#{name}: https://news.example/#{n}"}, attrs)
      {:ok, post} = Posts.create_post(author.id, attrs)
      post
    end

    Repo.insert!(%Hybridsocial.Content.CustomEmoji{
      shortcode: name,
      image_url: "https://e.example/#{n}.png",
      enabled: true
    })

    Repo.insert!(%Hybridsocial.Content.LinkPreview{
      url_hash: :crypto.hash(:sha256, "https://news.example/#{n}") |> Base.encode16(case: :lower),
      url: "https://news.example/#{n}",
      title: "News #{n}",
      fetched_at: DateTime.utc_now()
    })

    inner = post.(%{})
    middle = post.(%{"quote_id" => inner.id})
    outer = post.(%{"quote_id" => middle.id})

    image =
      Repo.insert!(%Hybridsocial.Media.MediaFile{
        identity_id: author.id,
        post_id: inner.id,
        content_type: "image/png",
        storage_path: "#{name}.png",
        file_size: 1
      })

    image_reply = post.(%{"parent_id" => inner.id, "target_media_id" => image.id})
    {:ok, _} = Posts.react(inner.id, viewer.id, "like")
    {:ok, boost} = Posts.boost(inner.id, viewer.id)

    poll_post = post.(%{}) |> Ecto.Changeset.change(post_type: "poll") |> Repo.update!()
    poll = Repo.insert!(%Poll{post_id: poll_post.id, multiple_choice: false})

    [_, second] =
      for i <- 0..1,
          do:
            Repo.insert!(%PollOption{
              poll_id: poll.id,
              position: i,
              text: "o#{i}",
              votes_count: i
            })

    Repo.insert!(%PollVote{poll_id: poll.id, option_id: second.id, identity_id: viewer.id})

    in_group = inner |> Map.put(:group_id, group.id)
    on_page = middle |> Map.put(:page_id, page.id)

    posts = [inner, middle, outer, image_reply, poll_post, in_group, on_page]

    {Enum.map(posts, &Repo.preload(&1, [:identity, :quote])),
     Repo.preload(boost, [:identity, post: [:identity, :quote]]), viewer}
  end

  test "a longer page takes no more queries" do
    {one, boost, viewer} = posts(1)

    more =
      one ++
        Enum.flat_map(2..4, fn n ->
          {posts, _, _} = posts(n)
          posts
        end)

    entries = fn posts ->
      [%{type: :boost, data: boost} | Enum.map(posts, &%{type: :post, data: &1})]
    end

    count = fn posts ->
      count_queries(fn ->
        PostSerializer.serialize_entries(entries.(posts), current_identity_id: viewer.id)
      end)
    end

    assert count.(more) == count.(one)
    assert count.(one) <= 35
  end
end
