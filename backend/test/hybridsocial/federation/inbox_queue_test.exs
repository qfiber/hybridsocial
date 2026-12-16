defmodule Hybridsocial.Federation.InboxQueueTest do
  # async: false, for the config switch and the worker, which uses the
  # test's connection.
  use Hybridsocial.DataCase, async: false

  alias Hybridsocial.Federation.{InboxItem, InboxQueue, InboxWorker}
  alias Hybridsocial.Social.Post

  @key "https://remote.example/users/ann#main-key"
  @actor "https://remote.example/users/ann"

  setup do
    Application.put_env(:hybridsocial, :federation_inbox_inline, false)
    on_exit(fn -> Application.put_env(:hybridsocial, :federation_inbox_inline, true) end)

    Repo.insert!(%Hybridsocial.Accounts.Identity{
      type: "user",
      handle: "ann_remote",
      is_local: false,
      ap_actor_url: @actor
    })

    :ok
  end

  defp note(n), do: "https://remote.example/notes/#{n}"

  defp create(n) do
    %{
      "id" => note(n) <> "/activity",
      "type" => "Create",
      "actor" => @actor,
      "object" => %{
        "id" => note(n),
        "type" => "Note",
        "attributedTo" => @actor,
        "content" => "note #{n}",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }
    }
  end

  defp delete(n) do
    %{"id" => note(n) <> "#delete", "type" => "Delete", "actor" => @actor, "object" => note(n)}
  end

  test "one author's activities go in order, others don't wait for them" do
    InboxQueue.enqueue(create(1), @key)
    InboxQueue.enqueue(delete(1), @key)
    # Someone else claiming to pass on the same author's.
    InboxQueue.enqueue(create(2), "https://relay.example/actor#main-key")

    assert [first, forwarded] = InboxQueue.claim(10)
    assert Jason.decode!(first.body)["type"] == "Create"
    assert forwarded.key_id =~ "relay"
    assert InboxQueue.claim(10) == []

    InboxQueue.process(first)
    assert [second] = InboxQueue.claim(10)
    assert Jason.decode!(second.body)["type"] == "Delete"
  end

  test "one that crashes is tried again later, without holding up the rest, then dropped" do
    # Makes decoding crash, like a bug in a handler would.
    Repo.insert!(%InboxItem{body: "{", sender: "s", run_at: DateTime.utc_now()})
    next = Repo.insert!(%InboxItem{body: "{}", sender: "s", run_at: DateTime.utc_now()})

    for attempt <- 1..3 do
      assert [%{body: "{", attempts: ^attempt} = item] = InboxQueue.claim(1)
      InboxQueue.process(item)
      InboxQueue.sweep()
      refute Enum.any?(InboxQueue.claim(1), &(&1.id == item.id))

      Repo.update_all(from(i in InboxItem, where: i.id == ^next.id), set: [running: false])
      Repo.update_all(InboxItem, set: [run_at: DateTime.add(DateTime.utc_now(), -1)])
    end

    InboxQueue.sweep()
    refute Repo.get_by(InboxItem, body: "{")
  end

  test "the worker finishes everything, with each author in order" do
    for n <- 1..15, do: InboxQueue.enqueue(create(n), @key)
    for n <- 1..5, do: InboxQueue.enqueue(delete(n), @key)
    # The same activity twice counts once.
    InboxQueue.enqueue(create(15), @key)

    start_supervised!(InboxWorker)
    InboxWorker.wake()

    assert wait_until(fn -> Repo.aggregate(InboxItem, :count) == 0 end)

    live = Repo.all(from p in Post, where: is_nil(p.deleted_at), select: p.ap_id)
    assert Enum.sort(live) == Enum.sort(for n <- 6..15, do: note(n))
  end

  test "the application starts it" do
    source = File.read!("lib/hybridsocial/application.ex")
    assert source =~ ~r/^\s+Hybridsocial\.Federation\.InboxWorker,$/m
  end

  defp wait_until(fun, tries \\ 250) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end
end
