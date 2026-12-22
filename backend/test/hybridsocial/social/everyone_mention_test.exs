defmodule Hybridsocial.Social.EveryoneMentionTest do
  use HybridsocialWeb.ConnCase, async: false

  import Ecto.Query

  alias Hybridsocial.{Accounts, Config, Notifications, Repo, Social}
  alias Hybridsocial.Accounts.Identity
  alias Hybridsocial.Content.MarkdownRenderer
  alias Hybridsocial.Federation.LocalUrl
  alias Hybridsocial.Notifications.Notification
  alias Hybridsocial.Social.{EveryoneMention, EveryoneMentionWorker, Posts}

  setup do
    author = create_trusted_user("ev_author")
    fan = create_user("ev_fan")
    {:ok, _} = Social.follow(fan.id, author.id)
    {:ok, author: author, fan: fan}
  end

  defp publish(author, attrs) do
    Posts.create_post(author.id, Map.put_new(attrs, "content", "hi @everyone"), author)
  end

  defp run, do: Enum.each(EveryoneMention.claim(10), &EveryoneMention.process/1)

  defp notified(post) do
    from(n in Notification,
      where: n.type == "mention_everyone" and n.target_id == ^post.id,
      select: n.recipient_id
    )
    |> Repo.all()
    |> Enum.sort()
  end

  test "both spellings, as a word of their own" do
    for text <- ["@everyone", "hi @Everyone!", "يا @الكل، أهلاً", "و@الكل", "(@everyone)"],
        do: assert(EveryoneMention.mentioned?(text), text)

    for text <- [
          nil,
          "everyone",
          "@everyone1",
          "@everyone@other.example",
          "me@everyone.com",
          "https://x.example/@everyone",
          "@الكلب"
        ],
        do: refute(EveryoneMention.mentioned?(text), inspect(text))
  end

  test "is marked in the post, and is nobody's handle", %{conn: conn} do
    for level <- [:none, :basic, :full_embeds], word <- ["@everyone", "@الكل"] do
      assert MarkdownRenderer.render("#{word} hi", level) =~
               ~s(<span class="mention">#{word}</span> hi)
    end

    html = MarkdownRenderer.render(~s{[x](https://x.example "hi @everyone")}, :full_embeds)
    refute html =~ "<span"

    assert LocalUrl.parse_mentions("@everyone @bob @everyone@x.example") ==
             [{"bob", nil}, {"everyone", "x.example"}]

    assert Accounts.handle_reserved?("Everyone")

    changeset =
      Identity.create_changeset(%Identity{}, %{"type" => "user", "handle" => "everyone"})

    assert {"is reserved", _} = changeset.errors[:handle]

    for compat <- ~w(native mastodon) do
      info = conn |> put_req_header("x-api-compat", compat) |> get("/api/v1/instance")

      assert json_response(info, 200)["configuration"]["everyone_mention"] ==
               %{"enabled" => true, "max_per_day" => 1}
    end
  end

  test "notifies the followers once, in the background", %{author: author, fan: fan} do
    create_user("ev_stranger")
    {:ok, post} = publish(author, %{})
    assert notified(post) == []

    [row] = EveryoneMention.claim(10)
    assert EveryoneMention.claim(10) == []
    EveryoneMention.process(row)
    # As after a crash that came before it was marked as done.
    EveryoneMention.process(row)
    assert notified(post) == [fan.id]
  end

  test "the worker picks it up", %{author: author, fan: fan} do
    start_supervised!(EveryoneMentionWorker)
    Phoenix.PubSub.subscribe(Hybridsocial.PubSub, "user:#{fan.id}")
    {:ok, post} = publish(author, %{})
    post_id = post.id

    assert_receive %{
                     event: "notification",
                     payload: %{type: "mention_everyone", target_id: ^post_id}
                   },
                   2_000

    # Let it finish before the test's database connection goes away.
    for pid <- Task.Supervisor.children(Hybridsocial.Federation.DeliveryTaskSupervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, _, _, _}, 2_000
    end
  end

  test "leaves out who muted, blocked, turned it off or is on another server", ctx do
    %{author: author, fan: fan} = ctx

    [muted, off, named, remote, blocked] =
      for name <- ~w(ev_muted ev_off ev_named ev_remote ev_blocked) do
        user = create_user(name)
        {:ok, _} = Social.follow(user.id, author.id)
        user
      end

    {:ok, _} = Social.mute(muted.id, author.id)
    {:ok, _} = Social.block(author.id, blocked.id)
    remote |> Ecto.Changeset.change(is_local: false) |> Repo.update!()

    {:ok, _} =
      Notifications.update_preference(off.id, "mention_everyone", %{
        in_app: false,
        push: false,
        email: false
      })

    {:ok, post} = publish(author, %{"content" => "@everyone and @#{named.handle}"})
    run()
    assert notified(post) == [fan.id]
  end

  test "a comment reaches only those who may see the post it is under", ctx do
    %{author: author, fan: fan} = ctx
    host = create_trusted_user("ev_host")
    both = create_user("ev_both")
    for id <- [both.id, author.id], do: {:ok, _} = Social.follow(id, host.id)
    {:ok, _} = Social.follow(both.id, author.id)

    {:ok, parent} = publish(host, %{"content" => "private", "visibility" => "followers"})
    {:ok, comment} = publish(author, %{"parent_id" => parent.id})
    run()

    assert notified(comment) == [both.id]
    refute fan.id in notified(comment)
  end

  test "a direct post notifies only the people it names", %{author: author, fan: fan} do
    {:ok, _} =
      publish(author, %{"content" => "@everyone @#{fan.handle}", "visibility" => "direct"})

    assert EveryoneMention.claim(10) == []
  end

  test "is limited per day, and deleting the post doesn't give it back", %{author: author} do
    {:ok, post} = publish(author, %{})
    {:ok, _} = Posts.delete_post(post.id, author.id)

    assert {:error, :trust_everyone_limit_reached} = publish(author, %{})
    assert {:ok, _} = publish(author, %{"content" => "no mention"})

    yesterday = DateTime.add(DateTime.utc_now(), -25, :hour)
    Repo.update_all(EveryoneMention, set: [inserted_at: yesterday])
    assert {:ok, _} = publish(author, %{})
  end

  test "0 a day turns it off", %{author: author} do
    start_supervised!(Config.Store)
    Config.set("everyone_mentions_per_day", 0)
    assert {:ok, _} = publish(author, %{})
    assert EveryoneMention.claim(10) == []
  end

  test "a scheduled post counts when it is published", %{author: author, fan: fan} do
    {:ok, _} = publish(author, %{})
    tomorrow = DateTime.add(DateTime.utc_now(), 1, :day)
    {:ok, scheduled} = publish(author, %{"scheduled_at" => tomorrow})
    run()

    Repo.update_all(EveryoneMention, set: [inserted_at: DateTime.add(tomorrow, -3, :day)])
    Posts.run_post_published_hooks(%{scheduled | published_at: DateTime.utc_now()})

    from(p in Social.Post, where: p.id == ^scheduled.id)
    |> Repo.update_all(set: [published_at: DateTime.utc_now()])

    run()
    assert notified(scheduled) == [fan.id]
  end

  test "new accounts can't use it", %{conn: conn} do
    newcomer = create_user("ev_newcomer")
    body = %{"content" => "hi @الكل"}

    response = conn |> auth_conn(newcomer) |> post("/api/v1/statuses", body)
    assert json_response(response, 403)["error"] == "trust.everyone_not_allowed"

    # Nor through a path that has no acting person to check beforehand.
    {:ok, _} = Posts.create_post(newcomer.id, body)
    assert EveryoneMention.claim(10) == []
  end
end
