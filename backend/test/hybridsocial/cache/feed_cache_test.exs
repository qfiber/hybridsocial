defmodule Hybridsocial.Cache.FeedCacheTest do
  use ExUnit.Case, async: true

  alias Hybridsocial.Cache

  test "invalidate_home_timeline/1 clears what the timeline controller cached" do
    Cache.set("feed:home:ser:feed-cache-test:chrono", [%{"id" => "1"}])
    Cache.FeedCache.invalidate_home_timeline("feed-cache-test")
    assert Cache.get("feed:home:ser:feed-cache-test:chrono") == nil
  end
end
