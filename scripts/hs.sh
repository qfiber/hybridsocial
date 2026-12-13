# Admin helper: run one Elixir expression inside the running backend.
#   source scripts/hs.sh        (from the directory holding .env)
#   hs 'RBAC.get_roles(find.("alice").id)'
# The expression runs with full privileges: only run what you would type yourself.
hs() {
  docker compose exec -T backend bin/hybridsocial rpc "
    import Ecto.Query, warn: false
    alias Hybridsocial.{Accounts, Config, Repo}, warn: false
    alias Hybridsocial.Auth.{IdentityRole, RBAC, Role, Webauthn}, warn: false
    find = fn handle -> Repo.get_by!(Accounts.Identity, handle: handle, is_local: true) end
    _ = find
    case ($1) do
      {:ok, %_{}} -> :ok
      other -> other
    end |> IO.inspect()
  " </dev/null
}
