defmodule HybridsocialWeb.Helpers.RoutePath do
  @moduledoc """
  The request path as the router matches it. `conn.request_path` is what the
  client typed: `/api/v1//auth/login/` and `/api/v1/auth/%6cogin` reach the same
  action, so a security rule matching on it can be walked around.
  """

  def routed_path(conn), do: "/" <> Enum.map_join(conn.path_info, "/", &URI.decode/1)
end
