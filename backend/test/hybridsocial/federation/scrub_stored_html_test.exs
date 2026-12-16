defmodule Hybridsocial.Federation.ScrubStoredHtmlTest do
  use Hybridsocial.DataCase, async: true

  alias Hybridsocial.Content.MarkdownRenderer
  alias Hybridsocial.Content.MarkdownRenderer.ScrubberStored
  alias Hybridsocial.Federation.RemoteMediaBackfill
  alias Hybridsocial.Social.{Post, Posts}

  @markdown """
  # Title

  @bob@x.example #Tag_a *i* ~~s~~ [link](https://x.example/?a=1&b=2 "t") 1 < 2 & "3"

  - [x] done

  3. three

  ```elixir
  a < b
  ```

  | a | b |
  |:--|--:|
  | 1 | 2 |

  ![alt](https://x.example/i.png)
  """

  test "HTML we rendered ourselves comes out unchanged" do
    for level <- [:none, :basic, :full, :full_embeds] do
      html = MarkdownRenderer.render(@markdown, level)
      assert ScrubberStored.sanitize(html) == html
    end
  end

  test "cleans stored posts across batches and is safe to repeat" do
    identity = create_user("scrubber", "scrubber@test.com")

    ids =
      for n <- 1..5 do
        {:ok, post} = Posts.create_post(identity.id, %{"content" => "post #{n}"})
        post.id
      end

    Post
    |> where([p], p.id in ^tl(ids))
    |> Repo.update_all(set: [content_html: "<p>ok</p><img src=x onerror=alert(1)>"])

    untouched = Repo.get!(Post, hd(ids)).content_html

    assert RemoteMediaBackfill.scrub_stored_html(2) == 4
    assert RemoteMediaBackfill.scrub_stored_html(2) == 0

    assert Repo.get!(Post, hd(ids)).content_html == untouched
    for id <- tl(ids), do: refute(Repo.get!(Post, id).content_html =~ "onerror")
  end
end
