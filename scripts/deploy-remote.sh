#!/usr/bin/env bash
# Runs ON THE SERVER, from the directory the source was unpacked into. Started by the "Deploy" workflow
# (.github/workflows/deploy.yml); safe to run again and again.
#
#   deploy.env       (optional) KEY=VALUE lines to write into .env: the domains and the service keys.
#   bootstrap.args   (optional) one argument per line for the first institution (see docs/DEPLOY.md).
#
# Secrets the server needs but nobody has to choose (database password, JWT secret, media-server secret) are
# made here the first time and never changed afterwards: changing the database password would lock the app out
# of its own data.
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n== %s\n' "$*"; }

# ── Docker ──
if ! command -v docker >/dev/null 2>&1; then
  say "Installing Docker"
  curl -fsSL https://get.docker.com | sh
fi
docker compose version >/dev/null

# ── .env ──
[ -f .env ] || { say "Creating .env"; cp .env.production.example .env; }
chmod 600 .env

get() { grep -E "^$1=" .env | tail -n1 | cut -d= -f2- || true; }
put() { # put KEY VALUE : replace the line, or add it
  local key="$1" value="$2" tmp
  tmp="$(mktemp)"
  grep -vE "^${key}=" .env > "$tmp" || true
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  cat "$tmp" > .env && rm -f "$tmp"
}

if [ -f deploy.env ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    key="${line%%=*}"; value="${line#*=}"
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || { echo "deploy.env: skipping a line that is not KEY=VALUE"; continue; }
    [ -n "$value" ] && put "$key" "$value"
  done < deploy.env
  rm -f deploy.env
fi

[ -n "$(get POSTGRES_PASSWORD)" ] || put POSTGRES_PASSWORD "$(openssl rand -hex 24)"
[ -n "$(get JWT_SECRET)" ]        || put JWT_SECRET "$(openssl rand -base64 36 | tr -d '\n=+/')"

for required in APP_DOMAIN API_DOMAIN ACME_EMAIL; do
  value="$(get "$required")"
  if [ -z "$value" ] || [[ "$value" == *example.org* ]]; then
    echo "ERROR: $required is not set. Give it to the Deploy workflow (see docs/DEPLOY.md)." >&2; exit 1
  fi
done

FILES=(-f compose.prod.yml)
if [ -n "$(get LIVE_DOMAIN)" ]; then
  [ -n "$(get LIVEKIT_API_KEY)" ]    || put LIVEKIT_API_KEY itqan
  [ -n "$(get LIVEKIT_API_SECRET)" ] || put LIVEKIT_API_SECRET "$(openssl rand -hex 32)"
  FILES+=(-f compose.live.yml)
fi

# ── A proxy that is already there ──
# Some servers run one Caddy container for several sites, and it holds ports 80 and 443. Itqan then must not start
# its own: it joins that proxy's network and adds its sites to that proxy's Caddyfile.
PROXY="${SHARED_PROXY_CONTAINER:-caddy-proxy}"
SHARED=""
if docker ps --format '{{.Names}}' | grep -qx "$PROXY"; then
  SHARED=1
  PROXY_NETWORK="$(docker inspect "$PROXY" --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' | awk '{print $1}')"
  [ -n "$PROXY_NETWORK" ] || { echo "ERROR: the proxy container $PROXY has no Docker network." >&2; exit 1; }
  export PROXY_NETWORK
  say "Shared proxy found ($PROXY, network $PROXY_NETWORK): Itqan will not start its own Caddy"
  FILES+=(-f compose.shared-proxy.yml)
  [ -n "$(get LIVE_DOMAIN)" ] && FILES+=(-f compose.shared-proxy.live.yml)
fi

proxy_caddyfile() { # the host path of the file the proxy reads as /etc/caddy/Caddyfile
  local bind src dst
  while IFS= read -r bind; do
    src="${bind%%:*}"; dst="${bind#*:}"; dst="${dst%%:*}"
    if [ "$dst" = /etc/caddy/Caddyfile ] && [ -f "$src" ]; then echo "$src"; return 0; fi
    if [ "$dst" = /etc/caddy ] && [ -f "$src/Caddyfile" ]; then echo "$src/Caddyfile"; return 0; fi
  done < <(docker inspect "$PROXY" --format '{{range .HostConfig.Binds}}{{println .}}{{end}}')
  return 1
}

register_with_proxy() {
  local file begin end tmp backup name
  begin="# >>> itqan (managed by scripts/deploy-remote.sh: do not edit between these lines)"
  end="# <<< itqan"
  file="$(proxy_caddyfile)" || { echo "ERROR: could not find the Caddyfile of $PROXY. Add the sites by hand (see docs/DEPLOY.md)." >&2; return 1; }
  say "Adding Itqan's sites to the proxy ($file)"
  backup="$file.before-itqan-$(date +%F-%H%M%S)"
  cp -p "$file" "$backup"

  tmp="$(mktemp)"
  # everything except our own block from an earlier run
  awk -v b="$begin" -v e="$end" '$0==b{skip=1;next} $0==e{skip=0;next} !skip' "$file" > "$tmp"
  for name in "$(get APP_DOMAIN)" "$(get API_DOMAIN)" "$(get LIVE_DOMAIN)"; do
    [ -n "$name" ] || continue
    if grep -qE "^[[:space:]]*(https?://)?${name//./\\.}([[:space:],:{]|\$)" "$tmp"; then
      rm -f "$tmp" "$backup"
      echo "ERROR: $name is already set up in the proxy's Caddyfile by something else. Remove that block first; nothing was changed." >&2
      return 1
    fi
  done
  {
    printf '\n%s\n' "$begin"
    printf '%s {\n\tencode zstd gzip\n\treverse_proxy itqan-web:3000\n}\n' "$(get APP_DOMAIN)"
    printf '%s {\n\tencode zstd gzip\n\trequest_body {\n\t\tmax_size 12MB\n\t}\n\treverse_proxy itqan-api:4000\n}\n' "$(get API_DOMAIN)"
    [ -n "$(get LIVE_DOMAIN)" ] && printf '%s {\n\treverse_proxy itqan-livekit:7880\n}\n' "$(get LIVE_DOMAIN)"
    printf '%s\n' "$end"
  } >> "$tmp"
  cat "$tmp" > "$file"; rm -f "$tmp"     # same file, so the container's mount still sees it

  # Other sites live in this file: check it before the proxy reads it, and put the old one back if it is wrong.
  if docker exec "$PROXY" caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 \
     && docker exec "$PROXY" caddy reload --config /etc/caddy/Caddyfile; then
    echo "Proxy reloaded. The file as it was: $backup"
    ls -1t "$file".before-itqan-* 2>/dev/null | tail -n +4 | xargs -r rm -f
  else
    cat "$backup" > "$file"
    docker exec "$PROXY" caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1 || true
    echo "ERROR: the proxy rejected the new configuration, so the old one was put back. The other sites are unaffected." >&2
    return 1
  fi
}

# ── Firewall (only if ufw is already on; a provider's own firewall is set in its dashboard) ──
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  say "Opening ports in ufw"
  ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null; ufw allow 443/udp >/dev/null
  if [ -n "$(get LIVE_DOMAIN)" ]; then ufw allow 7881/tcp >/dev/null; ufw allow 7882/udp >/dev/null; fi
fi

# ── Backup before migrations move the database forward (kept: the last 7) ──
if docker compose "${FILES[@]}" ps --status running postgres 2>/dev/null | grep -q postgres; then
  say "Backing up the database"
  mkdir -p backups
  docker compose "${FILES[@]}" exec -T postgres pg_dump -U itqan -Fc itqan > "backups/itqan-$(date +%F-%H%M%S).dump"
  ls -1t backups/*.dump | tail -n +8 | xargs -r rm -f
fi

say "Building and starting (the first build takes several minutes)"
docker compose "${FILES[@]}" up -d --build --remove-orphans

[ -z "$SHARED" ] || register_with_proxy

say "Loading the Quran text (skipped when already complete)"
docker compose "${FILES[@]}" run --rm api node dist/quran-seed.mjs

if [ -f bootstrap.args ]; then
  say "Creating the first institution (skips whatever already exists)"
  mapfile -t ARGS < bootstrap.args
  rm -f bootstrap.args
  docker compose "${FILES[@]}" run --rm api node dist/bootstrap.mjs "${ARGS[@]}"
fi

say "Waiting for the API"
for _ in $(seq 1 30); do
  if docker compose "${FILES[@]}" exec -T api node -e "fetch('http://127.0.0.1:4000/v1/health').then(r=>r.json()).then(j=>{console.log(JSON.stringify(j));process.exit(j.status==='ok'?0:1)}).catch(()=>process.exit(1))" 2>/dev/null; then
    ok=1; break
  fi
  sleep 4
done
docker compose "${FILES[@]}" ps
[ "${ok:-}" = 1 ] || { echo "ERROR: the API did not become healthy. Last lines of its log:" >&2; docker compose "${FILES[@]}" logs --tail 40 api >&2; exit 1; }

docker image prune -f >/dev/null 2>&1 || true
say "Done: https://$(get APP_DOMAIN)  (API: https://$(get API_DOMAIN)/v1/health)"
