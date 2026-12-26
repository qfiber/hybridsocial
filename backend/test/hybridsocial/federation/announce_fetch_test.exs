defmodule Hybridsocial.Federation.AnnounceFetchTest do
  @moduledoc "Boosts of posts we don't have yet."
  # async: false, the fetch stub is global.
  use Hybridsocial.DataCase, async: false

  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Federation.Inbox
  alias Hybridsocial.Social
  alias Hybridsocial.Social.{Boost, Post}

  @host "https://203.0.113.10"
  @account "#{@host}/accounts/gnutux"
  @channel "#{@host}/video-channels/gnutux_channel"
  @video "#{@host}/videos/watch/1"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    Application.put_env(:hybridsocial, :object_resolver_req_options, plug: {Req.Test, __MODULE__})
    on_exit(fn -> Application.delete_env(:hybridsocial, :object_resolver_req_options) end)

    # Already known, so that nothing goes out to the network for a profile.
    [_account, channel] =
      for {url, handle} <- [{@account, "pt_account"}, {@channel, "pt_channel"}] do
        Repo.insert!(%Identity{
          type: "user",
          handle: handle,
          display_name: handle,
          is_local: false,
          ap_actor_url: url,
          inbox_url: "#{url}/inbox"
        })
      end

    %{channel: channel, follower: create_user("viewer", "viewer@example.com")}
  end

  defp serve_video(attrs \\ %{}) do
    video =
      Map.merge(
        %{
          "id" => @video,
          "type" => "Video",
          "name" => "My <b>video</b>",
          "mediaType" => "text/markdown",
          "content" => "About **Linux**: https://example.org/",
          "to" => [@public],
          "cc" => ["#{@account}/followers"],
          "published" => "2026-12-21T08:37:53.963Z",
          "tag" => [%{"type" => "Hashtag", "name" => "GNUTUX"}],
          "url" => [
            %{"type" => "Link", "mediaType" => "video/mp4", "href" => "#{@host}/1.mp4"},
            %{"type" => "Link", "mediaType" => "text/html", "href" => "#{@host}/w/1"}
          ],
          "attributedTo" => [
            %{"type" => "Person", "id" => @account},
            %{"type" => "Group", "id" => @channel}
          ]
        },
        attrs
      )

    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/activity+json")
      |> Plug.Conn.send_resp(200, Jason.encode!(video))
    end)
  end

  defp announce do
    Inbox.process(%{
      "id" => "#{@video}/announces/1",
      "type" => "Announce",
      "actor" => @channel,
      "object" => @video,
      "to" => [@public]
    })
  end

  test "a followed PeerTube channel's video is loaded and boosted", ctx do
    {:ok, _} = Social.follow(ctx.follower.id, ctx.channel.id)
    serve_video()

    assert {:ok, %Boost{} = boost} = announce()
    assert boost.identity_id == ctx.channel.id

    post = Post |> Repo.get!(boost.post_id) |> Repo.preload(:identity)
    assert post.ap_id == @video
    assert post.identity.ap_actor_url == @account
    assert post.content =~ "video"
    assert post.content_html =~ "<strong>Linux</strong>"
    # The link card is made from the first link.
    assert [first | _] = Hybridsocial.Content.LinkPreviews.extract_urls(post.content)
    assert first == "#{@host}/w/1"
  end

  test "a video loaded late isn't put on top of Home as new", ctx do
    {:ok, _} = Social.follow(ctx.follower.id, ctx.channel.id)
    serve_video()
    {:ok, boost} = announce()

    post = Repo.get!(Post, boost.post_id)
    assert post.inserted_at == post.published_at
    # The boost itself is new.
    assert DateTime.after?(boost.inserted_at, post.inserted_at)
  end

  test "a date in the future is not taken over", ctx do
    {:ok, _} = Social.follow(ctx.follower.id, ctx.channel.id)
    serve_video(%{"published" => "2999-01-01T00:00:00Z"})
    {:ok, boost} = announce()

    assert DateTime.before?(Repo.get!(Post, boost.post_id).inserted_at, ~U[2999-01-01 00:00:00Z])
  end

  test "nothing is fetched for a booster nobody here follows" do
    Req.Test.stub(__MODULE__, fn _conn -> flunk("fetched") end)

    assert {:error, :post_not_found} = announce()
  end

  test "a post that isn't public is not stored", ctx do
    {:ok, _} = Social.follow(ctx.follower.id, ctx.channel.id)
    serve_video(%{"to" => ["#{@account}/followers"], "cc" => []})

    assert {:error, :post_not_found} = announce()
    refute Repo.get_by(Post, ap_id: @video)
  end

  test "a post removed here stays removed", ctx do
    {:ok, _} = Social.follow(ctx.follower.id, ctx.channel.id)
    serve_video()
    {:ok, boost} = announce()
    Post |> Repo.get!(boost.post_id) |> Post.soft_delete_changeset() |> Repo.update!()

    assert {:error, :post_not_found} = announce()
  end

  test "a long video description is shortened, not refused", ctx do
    {:ok, _} = Social.follow(ctx.follower.id, ctx.channel.id)
    serve_video(%{"content" => String.duplicate("word ", 2_000)})

    assert {:ok, %Boost{}} = announce()
  end

  # As bird.makeup sends a retweet; its server isn't asked for the post.
  describe "a boost that holds the whole post" do
    setup ctx do
      {:ok, _} = Social.follow(ctx.follower.id, ctx.channel.id)
      Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 404, ""))
      :ok
    end

    defp announce_note(note) do
      Inbox.process(%{
        "id" => "#{@host}/statuses/2/activity",
        "type" => "Announce",
        "actor" => @channel,
        "object" =>
          Map.merge(
            %{
              "id" => "#{@host}/statuses/1",
              "type" => "Note",
              "content" => "<p>A retweet</p>",
              "attributedTo" => @account,
              "to" => ["#{@account}/followers"],
              "cc" => [@public]
            },
            note
          ),
        "to" => ["#{@channel}/followers"],
        "cc" => [@public]
      })
    end

    test "takes it from the post's own server", ctx do
      assert {:ok, %Boost{} = boost} = announce_note(%{})
      assert boost.identity_id == ctx.channel.id
      post = Post |> Repo.get!(boost.post_id) |> Repo.preload(:identity)
      assert post.ap_id == "#{@host}/statuses/1"
      assert post.identity.ap_actor_url == @account
    end

    test "never from another server, nor in another server's name" do
      assert {:error, _} = announce_note(%{"id" => "https://203.0.113.99/statuses/1"})
      assert {:error, _} = announce_note(%{"attributedTo" => "https://203.0.113.99/users/x"})
      assert Repo.aggregate(Post, :count) == 0
    end

    test "a boosted Like (Lemmy) is passed over" do
      assert {:error, :post_not_found} = announce_note(%{"type" => "Like"})
    end
  end
end
