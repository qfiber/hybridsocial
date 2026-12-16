defmodule Hybridsocial.Cache.FeedCache do
  @moduledoc "Clears the first page of Home that `TimelineController` caches."

  alias Hybridsocial.Cache

  def invalidate_home_timeline(identity_id),
    do: Cache.delete("feed:home:ser:#{identity_id}:chrono")
end
