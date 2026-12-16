defmodule Hybridsocial.Federation.ActivityMapperTest do
  use ExUnit.Case, async: true

  alias Hybridsocial.Federation.ActivityMapper

  describe "to_post/1" do
    test "converts a Note to post attributes" do
      ap_object = %{
        "id" => "https://remote.example/objects/note-1",
        "type" => "Note",
        "content" => "<p>Hello world!</p>",
        "attributedTo" => "https://remote.example/users/alice",
        "published" => "2026-03-22T12:00:00Z",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"],
        "cc" => ["https://remote.example/users/alice/followers"],
        "sensitive" => false,
        "summary" => nil
      }

      result = ActivityMapper.to_post(ap_object)

      assert result["ap_id"] == "https://remote.example/objects/note-1"
      # Remote HTML content is stripped to plaintext for the `content` column;
      # the rendered HTML lives in `content_html`.
      assert result["content"] == "Hello world!"
      assert result["content_html"] == "<p>Hello world!</p>"
      assert result["post_type"] == "text"
      assert result["visibility"] == "public"
      assert result["sensitive"] == false
    end

    test "converts an Article to post attributes with article type" do
      ap_object = %{
        "id" => "https://remote.example/objects/article-1",
        "type" => "Article",
        "content" => "<p>Long form content</p>",
        "attributedTo" => "https://remote.example/users/bob",
        "published" => "2026-03-22T12:00:00Z",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }

      result = ActivityMapper.to_post(ap_object)
      assert result["post_type"] == "article"
    end

    test "handles content with sensitive flag and spoiler text" do
      ap_object = %{
        "id" => "https://remote.example/objects/sensitive-1",
        "type" => "Note",
        "content" => "Sensitive content",
        "sensitive" => true,
        "summary" => "Content warning",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }

      result = ActivityMapper.to_post(ap_object)
      assert result["sensitive"] == true
      assert result["spoiler_text"] == "Content warning"
    end

    test "determines followers visibility when public is not in to/cc" do
      ap_object = %{
        "id" => "https://remote.example/objects/followers-1",
        "type" => "Note",
        "content" => "Followers only",
        "to" => ["https://remote.example/users/alice/followers"],
        "cc" => []
      }

      result = ActivityMapper.to_post(ap_object)
      assert result["visibility"] == "followers"
    end

    test "determines direct visibility when no public or followers address" do
      ap_object = %{
        "id" => "https://remote.example/objects/direct-1",
        "type" => "Note",
        "content" => "Direct message",
        "to" => ["https://remote.example/users/specific-user"],
        "cc" => []
      }

      result = ActivityMapper.to_post(ap_object)
      assert result["visibility"] == "direct"
    end

    test "parses inReplyTo as parent_ap_id" do
      ap_object = %{
        "id" => "https://remote.example/objects/reply-1",
        "type" => "Note",
        "content" => "A reply",
        "inReplyTo" => "https://remote.example/objects/parent-1",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }

      result = ActivityMapper.to_post(ap_object)
      assert result["parent_ap_id"] == "https://remote.example/objects/parent-1"
    end

    test "extracts language from contentMap" do
      ap_object = %{
        "id" => "https://remote.example/objects/lang-1",
        "type" => "Note",
        "content" => "Bonjour",
        "contentMap" => %{"fr" => "Bonjour"},
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }

      result = ActivityMapper.to_post(ap_object)
      assert result["language"] == "fr"
    end

    test "parses published datetime" do
      ap_object = %{
        "id" => "https://remote.example/objects/time-1",
        "type" => "Note",
        "content" => "Timed post",
        "published" => "2026-03-22T15:30:00Z",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }

      result = ActivityMapper.to_post(ap_object)
      assert %DateTime{} = result["published_at"]
      assert result["published_at"].year == 2026
      assert result["published_at"].month == 3
      assert result["published_at"].day == 22
    end
  end

  describe "to_actor/1" do
    test "converts an AP actor to remote_actor attributes" do
      ap_actor = %{
        "id" => "https://remote.example/users/alice",
        "type" => "Person",
        "preferredUsername" => "alice",
        "name" => "Alice Wonderland",
        "inbox" => "https://remote.example/users/alice/inbox",
        "outbox" => "https://remote.example/users/alice/outbox",
        "followers" => "https://remote.example/users/alice/followers",
        "icon" => %{"type" => "Image", "url" => "https://remote.example/avatars/alice.png"},
        "publicKey" => %{
          "id" => "https://remote.example/users/alice#main-key",
          "publicKeyPem" => "-----BEGIN PUBLIC KEY-----\ntest\n-----END PUBLIC KEY-----"
        },
        "endpoints" => %{
          "sharedInbox" => "https://remote.example/inbox"
        }
      }

      result = ActivityMapper.to_actor(ap_actor)

      assert result.ap_id == "https://remote.example/users/alice"
      assert result.handle == "alice"
      assert result.domain == "remote.example"
      assert result.display_name == "Alice Wonderland"
      assert result.inbox_url == "https://remote.example/users/alice/inbox"
      assert result.avatar_url == "https://remote.example/avatars/alice.png"
      assert result.public_key == "-----BEGIN PUBLIC KEY-----\ntest\n-----END PUBLIC KEY-----"
      assert result.shared_inbox_url == "https://remote.example/inbox"
    end

    test "handles actor without optional fields" do
      ap_actor = %{
        "id" => "https://remote.example/users/bob",
        "type" => "Person",
        "preferredUsername" => "bob",
        "inbox" => "https://remote.example/users/bob/inbox"
      }

      result = ActivityMapper.to_actor(ap_actor)
      assert result.ap_id == "https://remote.example/users/bob"
      assert result.handle == "bob"
      assert result.avatar_url == nil
      assert result.shared_inbox_url == nil
    end
  end

  describe "to_reaction_type/1" do
    test "maps heart emoji to love" do
      assert ActivityMapper.to_reaction_type("❤️") == "love"
      assert ActivityMapper.to_reaction_type("❤") == "love"
    end

    test "maps laughing emoji to lol" do
      assert ActivityMapper.to_reaction_type("😂") == "lol"
    end

    test "maps thumbs up to like" do
      assert ActivityMapper.to_reaction_type("👍") == "like"
    end

    test "maps sad emoji to sad" do
      assert ActivityMapper.to_reaction_type("😢") == "sad"
    end

    test "maps angry emoji to angry" do
      assert ActivityMapper.to_reaction_type("😡") == "angry"
    end

    test "maps care emoji to care" do
      assert ActivityMapper.to_reaction_type("🤗") == "care"
    end

    test "maps wtf emoji to wtf" do
      assert ActivityMapper.to_reaction_type("😱") == "wtf"
    end

    test "defaults to like for unknown emoji" do
      assert ActivityMapper.to_reaction_type("🍕") == "like"
    end

    test "defaults to like for nil" do
      assert ActivityMapper.to_reaction_type(nil) == "like"
    end

    test "defaults to like for empty string" do
      assert ActivityMapper.to_reaction_type("") == "like"
    end
  end

  describe "extract_domain/1" do
    test "extracts domain from URL" do
      assert ActivityMapper.extract_domain("https://mastodon.social/users/test") ==
               "mastodon.social"
    end

    test "returns nil for nil input" do
      assert ActivityMapper.extract_domain(nil) == nil
    end
  end

  describe "extract_emojis/1" do
    test "pulls custom emojis from an actor/post tag list" do
      tag = [
        %{"type" => "Mention", "name" => "@bob"},
        %{
          "type" => "Emoji",
          "name" => ":freebsd:",
          "icon" => %{"type" => "Image", "url" => "https://remote.example/e/freebsd.png"}
        }
      ]

      assert ActivityMapper.extract_emojis(tag) == [
               %{
                 "shortcode" => "freebsd",
                 "url" => "https://remote.example/e/freebsd.png",
                 "static_url" => "https://remote.example/e/freebsd.png"
               }
             ]
    end

    test "drops emoji entries without an http(s) icon url" do
      tag = [
        %{"type" => "Emoji", "name" => ":x:", "icon" => %{"url" => "data:image/png;base64,AAA"}}
      ]

      assert ActivityMapper.extract_emojis(tag) == []
    end

    test "tolerates nil / non-list tags" do
      assert ActivityMapper.extract_emojis(nil) == []
      assert ActivityMapper.extract_emojis("nope") == []
    end
  end

  describe "extract_hashtags/1" do
    test "pulls Hashtag entries from a mixed tag list as {name, display} pairs" do
      tag = [
        %{"type" => "Mention", "name" => "@bob"},
        %{"type" => "Hashtag", "name" => "#PhotoGraphy", "href" => "https://remote.example/t/x"},
        %{"type" => "Emoji", "name" => ":cat:"}
      ]

      assert ActivityMapper.extract_hashtags(tag) == [{"photography", "PhotoGraphy"}]
    end

    test "handles names without a leading # and dedupes case-insensitively" do
      tag = [
        %{"type" => "Hashtag", "name" => "Elixir"},
        %{"type" => "Hashtag", "name" => "#elixir"}
      ]

      assert ActivityMapper.extract_hashtags(tag) == [{"elixir", "Elixir"}]
    end

    test "supports Unicode (Arabic) tags" do
      tag = [%{"type" => "Hashtag", "name" => "#مرحبا"}]
      assert ActivityMapper.extract_hashtags(tag) == [{"مرحبا", "مرحبا"}]
    end

    test "rejects malformed / non-tag names so junk can't reach the hashtags table" do
      tag = [
        %{"type" => "Hashtag", "name" => "#has space"},
        %{"type" => "Hashtag", "name" => "#123"},
        %{"type" => "Hashtag", "name" => "#"},
        %{"type" => "Hashtag", "name" => 42}
      ]

      assert ActivityMapper.extract_hashtags(tag) == []
    end

    test "tolerates nil / non-list tags" do
      assert ActivityMapper.extract_hashtags(nil) == []
      assert ActivityMapper.extract_hashtags("nope") == []
    end
  end

  describe "normalize_profile_url/1" do
    test "keeps an http(s) string" do
      assert ActivityMapper.normalize_profile_url("https://host/@bob") == "https://host/@bob"
    end

    test "unwraps a Link object and a list" do
      assert ActivityMapper.normalize_profile_url(%{"href" => "https://host/@bob"}) ==
               "https://host/@bob"

      assert ActivityMapper.normalize_profile_url(["https://host/@bob", "x"]) ==
               "https://host/@bob"
    end

    test "rejects non-http and unknown shapes" do
      assert ActivityMapper.normalize_profile_url("javascript:alert(1)") == nil
      assert ActivityMapper.normalize_profile_url(nil) == nil
    end
  end

  describe "resolve_remote_content_type/2" do
    test "prefers a concrete peer-declared mediaType" do
      assert ActivityMapper.resolve_remote_content_type("image/png", "https://x/a") ==
               "image/png"

      assert ActivityMapper.resolve_remote_content_type("video/mp4", "https://x/a.png") ==
               "video/mp4"
    end

    test "infers from the URL extension when mediaType is missing or generic" do
      png = "https://libera.site/_stats/pixelfed/userdiff20260711.13.png"
      assert ActivityMapper.resolve_remote_content_type(nil, png) == "image/png"
      assert ActivityMapper.resolve_remote_content_type("", png) == "image/png"

      assert ActivityMapper.resolve_remote_content_type("application/octet-stream", png) ==
               "image/png"

      assert ActivityMapper.resolve_remote_content_type(nil, "https://x/clip.mp4") ==
               "video/mp4"
    end

    test "ignores query strings and falls back to octet-stream for unknown extensions" do
      assert ActivityMapper.resolve_remote_content_type(nil, "https://x/a.jpg?v=2") ==
               "image/jpeg"

      assert ActivityMapper.resolve_remote_content_type(nil, "https://x/thing") ==
               "application/octet-stream"

      assert ActivityMapper.resolve_remote_content_type(nil, nil) == "application/octet-stream"
    end
  end

  describe "strip_inline_images/1" do
    test "drops inline <img> but keeps surrounding markup" do
      html = ~s(<p>Charts:</p><img src="https://libera.site/a.png" alt="chart"><p>end</p>)
      result = ActivityMapper.strip_inline_images(html)

      refute result =~ "<img"
      assert result =~ "<p>Charts:</p>"
      assert result =~ "<p>end</p>"
    end

    test "preserves custom-emoji images" do
      html = ~s(hi <img class="emoji" src="https://x/blob.png" alt=":blob:"> there)
      assert ActivityMapper.strip_inline_images(html) == html
    end

    test "handles multiple images and passes through nil / non-binary" do
      html = ~s(<img src="1.png"><img src="2.png">text)
      assert ActivityMapper.strip_inline_images(html) == "text"
      assert ActivityMapper.strip_inline_images(nil) == nil
    end
  end

  describe "to_post/1 inline image handling" do
    test "content_html carries nothing that can run or restyle the page" do
      html =
        ActivityMapper.remote_html("""
        <p>Hi <a href="https://x.example/@bob" class="u-url mention fixed inset-0">@bob</a></p>\
        <script>alert(1)</script><svg onload=alert(1)><a href="javascript:alert(1)" onclick="x()">a</a>\
        <div style="position:fixed">b</div><iframe src="https://x.example"></iframe>\
        <img class="emoji" src="https://x.example/e.png" alt=":e:" onerror="x()">\
        """)

      assert html =~ ~s(<a href="https://x.example/@bob" class="u-url mention">@bob</a>)
      assert html =~ ~s(<img class="emoji" src="https://x.example/e.png" alt=":e:" />)
      refute html =~ ~r/<script|<svg|<iframe|javascript:|\son\w+=|style=|fixed/
      assert ActivityMapper.remote_html(%{"not" => "text"}) == nil
    end

    test "strips inline images from content_html while keeping plaintext" do
      ap_object = %{
        "id" => "https://remote.example/objects/note-img",
        "type" => "Note",
        "content" => ~s(<p>See chart</p><img src="https://remote.example/c.png" alt="c">),
        "attributedTo" => "https://remote.example/users/alice",
        "published" => "2026-03-22T12:00:00Z",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }

      result = ActivityMapper.to_post(ap_object)

      refute result["content_html"] =~ "<img"
      assert result["content_html"] =~ "See chart"
      assert result["content"] == "See chart"
    end
  end
end
