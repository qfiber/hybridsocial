#!/bin/sh
# Installs HybridSocial on this server: asks a few questions, writes .env, starts
# everything and creates your account. Safe to run again: it keeps what is there.
#
# Any question can be answered beforehand, as in:
#   DOMAIN=social.example.com OWNER_HANDLE=alice OWNER_EMAIL=alice@example.com \
#     CLOUDFLARE=no SETUP_EMAIL=no ./install.sh
set -eu
cd "$(dirname "$0")"

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33mWarning: %s\033[0m\n' "$*"; }
die() { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

# ask VARIABLE "question" pattern "what is wrong when it doesn't match"
ask() {
  eval "answer=\${$1:-}"
  while ! printf '%s\n' "$answer" | grep -Eq "$3"; do
    [ -z "$answer" ] || printf '%s\n' "$4"
    printf '%s ' "$2"
    read -r answer || die "No answer given."
  done
  eval "$1=\$answer"
}

yes_no='^([Yy]|[Yy]es|[Nn]|[Nn]o)$'
an_email='^[A-Za-z0-9._+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$'
a_handle='^[A-Za-z0-9_]{1,20}$'
handle_rule="Up to 20 letters, digits and _ only."
yes() { case "$1" in [Yy]*) return 0 ;; *) return 1 ;; esac; }

# set_env NAME VALUE, written so that Compose takes the value literally.
set_env() {
  case "$2" in *"'"*) die "$1 can't contain a ' character." ;; esac
  { grep -v "^$1=" .env || true; printf "%s='%s'\n" "$1" "$2"; } >.env.new
  cat .env.new >.env
  rm .env.new
}

# ---- Is this server suitable? ----

[ "$(uname -m)" = x86_64 ] || die "Only x86-64 servers are supported for now. This one is $(uname -m)."
for tool in openssl docker; do
  command -v "$tool" >/dev/null || die "$tool is missing. To get Docker: curl -fsSL https://get.docker.com | sudo sh"
done
docker compose version >/dev/null 2>&1 || die "Docker's Compose plugin is missing: https://docs.docker.com/compose/install/linux/"
docker info >/dev/null 2>&1 || die "Docker isn't running, or you may not use it. Try again with sudo."

memory=$(awk '/^MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
[ "$memory" -ge 3500 ] || warn "this server has $memory MB of memory. 4 GB is the least that works well."
disk=$(df -Pm . | awk 'NR == 2 {print $4}')
[ "$disk" -ge 15000 ] || warn "only $disk MB of disk space is free. 20 GB is recommended."

# ---- Questions ----

umask 077
# Never written anew once it holds a password: the keys in it can't be replaced.
if grep -q '^DB_PASSWORD=.' .env 2>/dev/null; then
  DOMAIN=$(sed -n "s/^DOMAIN=//p" .env | tr -d "'\"")
  say "Using the settings in .env, for $DOMAIN."
else
  say "Your server's address"
  echo "Choose it carefully: it is part of every account's name and can't be changed later."
  ask DOMAIN "Domain (such as social.example.com):" \
    '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' "That isn't a domain. Leave out https://, and use small letters."
  getent hosts "$DOMAIN" >/dev/null 2>&1 ||
    warn "$DOMAIN doesn't lead anywhere yet. Add a DNS record for it that points at this server."
  ask CLOUDFLARE "Is it proxied through Cloudflare (orange cloud)? [y/n]" "$yes_no" "Please answer y or n."

  say "Your account"
  ask OWNER_HANDLE "Handle, without the @ (such as alice):" "$a_handle" "$handle_rule"
  ask OWNER_EMAIL "Email:" "$an_email" "That isn't an email address."

  say "Sending email"
  echo "Needed before other people can sign up, as they confirm their address. You can add it later."
  ask SETUP_EMAIL "Set it up now, with an SMTP server? [y/n]" "$yes_no" "Please answer y or n."
  if yes "$SETUP_EMAIL"; then
    ask SMTP_HOST "SMTP server:" '^[A-Za-z0-9.-]+$' "That isn't a server's name."
    ask SMTP_PORT "Port (usually 587):" '^[0-9]+$' "That isn't a port."
    ask SMTP_USER "User name:" '.' ""
    if [ -z "${SMTP_PASSWORD:-}" ]; then
      printf 'Password (not shown): '
      stty -echo 2>/dev/null || true
      read -r SMTP_PASSWORD
      stty echo 2>/dev/null || true
      echo
    fi
    ask MAIL_FROM "Sender address your provider allows (such as noreply@$DOMAIN):" "$an_email" "That isn't an email address."
  fi

  for port in 80 443; do
    if command -v ss >/dev/null && [ -n "$(ss -Hltn "sport = :$port")" ]; then
      die "Port $port is in use by another program, such as Apache or nginx. Stop it, then run this again."
    fi
  done

  cp .env.production.example .env
  chmod 600 .env
  set_env DOMAIN "$DOMAIN"
  if yes "$CLOUDFLARE"; then set_env CADDY_TLS internal; set_env CADDY_PROTOCOLS h1; else set_env CADDY_TLS "$OWNER_EMAIL"; fi
  if yes "$SETUP_EMAIL"; then
    for name in SMTP_HOST SMTP_PORT SMTP_USER SMTP_PASSWORD MAIL_FROM; do
      eval "set_env $name \"\$$name\""
    done
  fi
  for log in /dev/null /var/log/auth.log /var/log/secure; do
    if [ -f "$log" ] || [ "$log" = /dev/null ]; then set_env SSH_LOG "$log"; fi
  done
fi
# Fills in only what is missing.
sh docker/generate-secrets.sh .env >/dev/null

# ---- Start ----

say "Downloading (about 2 GB)"
docker compose pull --quiet
say "Starting, which takes a few minutes"
docker compose up -d --quiet-pull || die "Something didn't start. See: docker compose logs --tail=50"

rpc() { docker compose exec -T backend bin/hybridsocial rpc "$1" </dev/null; }

tries=0
until owned=$(rpc 'IO.puts(Hybridsocial.Auth.RBAC.owner_exists?())' 2>/dev/null); do
  tries=$((tries + 1))
  [ "$tries" -lt 60 ] || die "The server didn't answer. See: docker compose logs --tail=50 backend"
  sleep 3
done
if [ "$owned" = true ]; then
  say "HybridSocial is running at https://$DOMAIN"
  exit 0
fi

while :; do
  ask OWNER_HANDLE "Your handle, without the @ (such as alice):" "$a_handle" "$handle_rule"
  ask OWNER_EMAIL "Your email:" "$an_email" "That isn't an email address."
  account=$(rpc "Hybridsocial.Release.create_owner(\"$OWNER_HANDLE\", \"$OWNER_EMAIL\")")
  case "$account" in *Password:*) break ;; esac
  printf '%s\n' "$account"
  [ -t 0 ] || die "Your account wasn't created. Run this again with another OWNER_HANDLE or OWNER_EMAIL."
  OWNER_HANDLE='' OWNER_EMAIL=''
done

say "HybridSocial is running at https://$DOMAIN"
cat <<END
$account

1. Log in and choose a password of your own.
2. Turn on two-factor authentication in your account settings.
3. Open https://$DOMAIN/admin to name your server and set who may join.

Keep a copy of the file $(pwd)/.env somewhere safe. Without the keys in it, a
backup of your data can't be read.
END
