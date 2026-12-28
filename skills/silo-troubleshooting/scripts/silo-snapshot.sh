#!/usr/bin/env bash
# Read-only snapshot of a Silo deployment for troubleshooting.
#
# No restarts, no database changes. Silo's readiness check, which it calls,
# writes and removes a small test file in artwork storage.
# It never prints SECRET_KEY, passwords, or the process/container environment.
#
# Usage:
#   silo-snapshot.sh                      # Docker Compose (from folder with docker-compose.yml), or Synology DSM if installed
#   silo-snapshot.sh --container Silo     # plain Docker / Unraid; give the Silo container name
#   silo-snapshot.sh --native             # native Linux binary, systemd unit, or community Synology DSM package
#   silo-snapshot.sh --service silo       # systemd unit name for native installs (implies --native; default: silo)
#   silo-snapshot.sh --env-file PATH      # .env file for native installs (implies --native)
#   silo-snapshot.sh --log-file PATH      # log file for native installs without journald (implies --native)
#   silo-snapshot.sh --pg-socket DIR      # PostgreSQL Unix-socket directory for native installs (implies --native)
#   silo-snapshot.sh --port 8090          # host port for the health checks (default: PORT from .env, else 8080 native or 8090 Docker/DSM)
#   silo-snapshot.sh --lines 300          # how many recent log lines to show errors from (default 400)
#   silo-snapshot.sh --since 24h          # Docker/journal summary window (default 6h; files use 5000 lines)
#
# On another machine, pipe it over SSH (the script reads nothing else from stdin):
#   ssh user@host 'cd /path/to/compose/dir && bash -s -- --since 24h' < silo-snapshot.sh

set -u

container=""
native=false
service=""
env_file=""
log_file=""
pg_socket=""
port=""
lines=400
since=6h
dsm_root="${SILO_DSM_PKG_ROOT:-/var/packages/silo}"

while [ $# -gt 0 ]; do
  case "$1" in
    --container|--service|--env-file|--log-file|--pg-socket|--port|--lines|--since)
      if [ $# -lt 2 ] || [ -z "$2" ]; then echo "$1 needs a value" >&2; exit 2; fi ;;
  esac
  case "$1" in
    --container) container="$2"; shift 2 ;;
    --native) native=true; shift ;;
    --service) service="$2"; native=true; shift 2 ;;
    --env-file) env_file="$2"; native=true; shift 2 ;;
    --log-file) log_file="$2"; native=true; shift 2 ;;
    --pg-socket) pg_socket="$2"; native=true; shift 2 ;;
    --port) port="$2"; shift 2 ;;
    --lines) lines="$2"; shift 2 ;;
    --since) since="$2"; shift 2 ;;
    -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ -n "$container" ] && [ "$native" = true ]; then
  echo "--container cannot be combined with --native options" >&2
  exit 2
fi

service="${service%.service}"
if [ -n "$pg_socket" ] && [[ "$pg_socket" != /* ]]; then
  echo "--pg-socket needs an absolute directory" >&2
  exit 2
fi

section() { printf '\n===== %s =====\n' "$1"; }

# Mask credentials that can appear in log lines. Silo already redacts known
# secret fields before logging; this is a second net, not a guarantee.
redact() {
  # A Live playback URL carries a bearer grant in the path. Drop the whole
  # suffix, including any query, for both plain and JSON-escaped slashes.
  sed -E \
    -e 's#(/[Tt][Vv]\\?/+[Ll][Ii][Vv][Ee]\\?/+[Ss]\\?/+)[^[:space:]"]+#\1[REDACTED]#g' \
    -e 's#(postgres(ql)?|rediss?)://[^@/[:space:]]+@#\1://[REDACTED]@#g' \
    -e 's#([Bb][Ee][Aa][Rr][Ee][Rr] )[A-Za-z0-9._~+/=-]+#\1[REDACTED]#g' \
    -e 's#sa_[A-Za-z0-9_-]{8,}#sa_[REDACTED]#g' \
    -e 's#snk1_[A-Za-z0-9_-]+#snk1_[REDACTED]#g' \
    -e 's#([A-Za-z_-]*([Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Tt][Oo][Kk][Ee][Nn]|[Aa][Pp][Ii]_?[Kk][Ee][Yy]|[Mm][Aa][Ss][Tt][Ee][Rr]_?[Kk][Ee][Yy])[A-Za-z_-]*=)("?)[^[:space:]",&]+#\1\3[REDACTED]#g' \
    -e 's#([A-Za-z_-]*([Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Tt][Oo][Kk][Ee][Nn]|[Aa][Pp][Ii]_?[Kk][Ee][Yy]|[Mm][Aa][Ss][Tt][Ee][Rr]_?[Kk][Ee][Yy])[A-Za-z_-]*"[[:space:]]*:[[:space:]]*")[^"]+#\1[REDACTED]#g'
}

# Read one non-secret key from an env file without sourcing it.
env_value() {
  local f="${2:-$env_file}"
  [ -f "$f" ] && [ -r "$f" ] || return 0
  grep -E "^[[:space:]]*$1=" < "$f" | tail -n 1 | cut -d= -f2- | tr -d '\r' | sed -E 's/^["'\'']//; s/["'\'']$//'
}

valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 > 0 && 10#$1 <= 65535 ))
}

# Only probe an unambiguous local target. Never pass the connection string
# to a command or guess which of several installed clusters belongs to Silo.
native_postgres() {
  local raw authority query item host="" user=silo db_port=5432 bin pg_dir
  local -a fields
  local seen=" "
  raw="$(env_value DATABASE_URL)"
  case "$raw" in
    postgres://*|postgresql://*)
      authority="${raw#*://}"
      authority="${authority%%[/?]*}"
      if [[ "$authority" == *@* ]]; then
        user="${authority%@*}"
        user="${user%%:*}"
        authority="${authority##*@}"
      fi
      case "$authority" in
        *,*) return 1 ;;
        \[*\]) host="$authority" ;;
        *:*) db_port="${authority##*:}"; host="${authority%:*}" ;;
        *) host="$authority" ;;
      esac
      query=""
      [[ "$raw" == *\?* ]] && query="${raw#*\?}"
      IFS='&' read -r -a fields <<< "$query"
      ;;
    "")
      if [ "$dsm" = true ] && [ -r "$env_file" ] && [ -z "$(env_value DATABASE_URL_FILE)" ]; then
        host="$dsm_root/var/run"
      fi
      fields=("") ;;
    *)
      # Quoted or escaped keyword values require a full connection parser.
      [[ "$raw" != *[\'\"\\]* ]] || return 1
      read -r -a fields <<< "$raw"
      for item in "${fields[@]+"${fields[@]}"}"; do
        [[ "$item" == ?*=* ]] || return 1
      done ;;
  esac
  for item in "${fields[@]+"${fields[@]}"}"; do
    case "$item" in
      host=*|port=*|user=*)
        # Skip duplicate target keys instead of guessing precedence.
        [[ "$seen" != *" ${item%%=*} "* ]] || return 1
        seen+="${item%%=*} " ;;
    esac
    case "$item" in
      host=*) host="${item#*=}" ;;
      port=*) db_port="${item#*=}" ;;
      user=*) user="${item#*=}" ;;
      hostaddr=*|service=*|*%*=*) return 1 ;;
    esac
  done
  host="${pg_socket:-$host}"
  host="${host//%2[Ff]//}"
  case "$host" in
    /*) [[ "$host" != *[,%]* ]] || return 1 ;;
    localhost|127.0.0.1|::1) ;;
    '[::1]') host=::1 ;;
    *) return 1 ;;
  esac
  valid_port "$db_port" && [[ "$user" =~ ^[a-zA-Z0-9_.-]+$ ]] || return 1

  if [[ "$host" == /* ]]; then
    echo "PostgreSQL Unix-socket directory: $host"
    if [ ! -d "$host" ] || [ ! -x "$host" ]; then
      echo "  directory missing or inaccessible to the current account; readiness unknown"
      return 0
    fi
    ls -ld "$host" 2>&1
    ls -l "$host/.s.PGSQL.$db_port" 2>&1
  fi
  pg_dir="$dsm_root/target/pgsql/usr/lib/postgresql/18"
  if [ "$dsm" = true ] && [ "$dsm_root" = /var/packages/silo ] && [ -x "$pg_dir/bin/pg_isready" ]; then
    bin="$pg_dir/bin/pg_isready"
  elif have pg_isready; then
    bin=pg_isready
  else
    echo "pg_isready not installed; check /api/v1/ready"
    return 0
  fi
  echo "PostgreSQL readiness from the current account:"
  # libpq can use the caller's address or service even with an explicit host.
  (unset PGHOSTADDR PGSERVICE PGSERVICEFILE
   "$bin" -h "$host" -p "$db_port" -U "$user" -d postgres) 2>&1 || true
}

bundled_postgres() {
  if [ -n "$cid" ] && docker exec "$cid" test -f /run/silo-omnibus/postgres.enabled </dev/null 2>/dev/null; then
    docker exec -u silo "$cid" pg_isready -h /run/postgresql -U silo -d postgres </dev/null 2>&1
  else
    echo "No bundled PostgreSQL detected; check the database service and /api/v1/ready"
  fi
}

bundled_redis() {
  if [ -n "$cid" ] && docker exec "$cid" test -f /run/silo-omnibus/redis.enabled </dev/null 2>/dev/null; then
    echo "Bundled Redis (NOAUTH means the service answered and requires authentication):"
    docker exec "$cid" redis-cli ping </dev/null 2>&1
  else
    echo "No bundled Redis detected; check the configured service if enabled"
  fi
}

have() { command -v "$1" >/dev/null 2>&1; }

dsm=false
if [ -z "$service" ] && [ -d "$dsm_root" ] && { [ -f "$dsm_root/INFO" ] || [ -x "$dsm_root/target/bin/silo" ]; }; then
  dsm=true
fi

has_native_hint() {
  local unit="${service:-silo}"
  [ "$dsm" = true ] && return 0
  have systemctl && systemctl cat "${unit}.service" >/dev/null 2>&1 && return 0
  have pgrep && pgrep -x silo >/dev/null 2>&1 && return 0
  return 1
}

has_compose_file() {
  [ -n "${COMPOSE_FILE:-}" ] || [ -n "$(env_value COMPOSE_FILE .env)" ] ||
    [ -f compose.yaml ] || [ -f compose.yml ] ||
    [ -f docker-compose.yaml ] || [ -f docker-compose.yml ]
}

mode="compose"
if [ "$native" = true ]; then
  mode="native"
elif [ -n "$container" ]; then
  if ! have docker; then
    echo "docker is not installed or not on PATH; cannot inspect --container $container." >&2
    exit 1
  fi
  mode="docker"
elif ! have docker; then
  if ! has_compose_file && has_native_hint; then
    mode="native"
  else
    echo "Docker is unavailable and the deployment could not be selected automatically." >&2
    echo "If Silo runs directly on this host, re-run with --native (and --env-file / --log-file / --service if custom)." >&2
    exit 1
  fi
else
  compose_out="$(docker compose ps -a -q silo 2>&1)"
  compose_rc=$?
  if [ "$compose_rc" -ne 0 ] || [ -z "$compose_out" ]; then
    if [ "$dsm" = true ] && ! has_compose_file; then
      mode="native"
    else
      if [ "$compose_rc" -ne 0 ]; then
        echo "docker compose reported:" >&2
        printf '%s\n' "$compose_out" | redact | sed 's/^/  /' >&2
      fi
      echo "No Compose service named 'silo' found from this directory." >&2
      echo "Run this from the directory that holds docker-compose.yml, pass --container <name>, or pass --native." >&2
      echo "Containers that look like Silo:" >&2
      docker ps -a --format '  {{.Names}}  {{.Image}}  {{.Status}}' | grep -i silo >&2 || true
      exit 1
    fi
  fi
fi

if [ "$mode" != native ]; then
  dsm=false
  [ ! -f .env ] || env_file=".env"
else
  if [ -z "$env_file" ]; then
    if [ "$dsm" = true ]; then
      env_file="$dsm_root/var/.env"
    elif [ -z "$service" ] || [ "$service" = silo ]; then
      for candidate in /etc/silo/silo.env /etc/default/silo; do
        if [ -f "$candidate" ]; then env_file="$candidate"; break; fi
      done
    fi
  fi
  [ -n "$service" ] || service="silo"
  if [ "$dsm" = true ] && [ -z "$log_file" ]; then
    log_file="$dsm_root/var/logs/silo.log"
  fi
fi

silo_exec() {
  # </dev/null: when this script is piped to `bash -s`, exec would otherwise
  # swallow the rest of the script from stdin.
  if [ "$mode" = compose ]; then
    docker compose exec -T silo "$@" </dev/null
  else
    docker exec "$container" "$@" </dev/null
  fi
}

silo_logs_since() {
  if [ "$mode" = compose ]; then
    docker compose logs --no-color --since "$since" silo 2>&1
  elif [ "$mode" = docker ]; then
    docker logs --since "$since" "$container" 2>&1
  elif [ -n "$log_file" ]; then
    if [ -f "$log_file" ] && [ -r "$log_file" ]; then tail -n 5000 < "$log_file" 2>&1; else echo "(cannot read $log_file; check permissions)"; fi
  elif have journalctl && systemctl cat "${service}.service" >/dev/null 2>&1; then
    journalctl -u "${service}.service" --no-pager --since "-${since#-}" 2>&1
  fi
}

silo_logs_tail() {
  local n="$1"
  if [ "$mode" = compose ]; then
    docker compose logs --no-color --tail "$n" silo 2>&1
  elif [ "$mode" = docker ]; then
    docker logs --tail "$n" "$container" 2>&1
  elif [ -n "$log_file" ]; then
    if [ -f "$log_file" ] && [ -r "$log_file" ]; then tail -n "$n" < "$log_file" 2>&1; else echo "(cannot read $log_file; check permissions)"; fi
  elif have journalctl && systemctl cat "${service}.service" >/dev/null 2>&1; then
    journalctl -u "${service}.service" --no-pager -n "$n" 2>&1
  else
    echo "(no native log source found; pass --log-file <path> or --service <unit>)"
  fi
}

[ -n "$port" ] || port="$(env_value PORT)"
if [ -z "$port" ]; then
  if [ "$mode" = native ] && [ "$dsm" = false ]; then port=8080; else port=8090; fi
fi

if ! valid_port "$port"; then
  echo "Invalid HTTP port; specify --port 1 through 65535" >&2
  exit 2
fi

section "When and where"
date -u '+%Y-%m-%dT%H:%M:%SZ'
uname -srm
echo "mode: $mode"
if [ "$mode" != native ]; then
  docker version --format 'docker client {{.Client.Version}}, server {{.Server.Version}}' 2>/dev/null
  [ "$mode" = compose ] && docker compose version 2>/dev/null
else
  if [ -r /etc.defaults/VERSION ]; then
    dsm_ver="$(env_value productversion /etc.defaults/VERSION)"
    dsm_build="$(env_value buildnumber /etc.defaults/VERSION)"
    dsm_fix="$(env_value smallfixnumber /etc.defaults/VERSION)"
    [ -n "$dsm_ver" ] && echo "Synology DSM: ${dsm_ver}-${dsm_build}${dsm_fix:+ Update $dsm_fix}"
  fi
  if [ "$dsm" = true ] && [ -r "$dsm_root/INFO" ]; then
    spk_ver="$(env_value version "$dsm_root/INFO")"
    spk_arch="$(env_value arch "$dsm_root/INFO")"
    echo "DSM package ($dsm_root): version=${spk_ver:-unknown} arch=${spk_arch:-unknown}"
  fi
fi

if [ "$mode" != native ]; then
  section "Compose file check"
  if [ "$mode" = compose ]; then
    # --quiet prints only errors, never the resolved configuration (which holds secrets).
    if config_err="$(docker compose config --quiet 2>&1)"; then
      echo "compose configuration is valid"
    else
      printf '%s\n' "$config_err" | redact
    fi
  else
    echo "(skipped: plain Docker mode)"
  fi

  section "Containers"
  if [ "$mode" = compose ]; then
    docker compose ps -a --format 'table {{.Service}}\t{{.Image}}\t{{.Status}}' 2>/dev/null || docker compose ps -a
  else
    docker ps -a --filter "name=^/${container}$" --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
  fi

  section "Silo container state and image"
  cid="$container"
  [ "$mode" = compose ] && cid="$(docker compose ps -a -q silo 2>/dev/null)"
  if [ -n "$cid" ]; then
    docker inspect --format 'restarts={{.RestartCount}} oom_killed={{.State.OOMKilled}} exit_code={{.State.ExitCode}} started={{.State.StartedAt}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid"
    image_id="$(docker inspect --format '{{.Image}}' "$cid" 2>/dev/null)"
    [ -n "$image_id" ] && docker image inspect --format 'image digest: {{join .RepoDigests " "}}' "$image_id" 2>/dev/null
  fi
else
  section "Native service and process state"
  if [ "$dsm" = true ]; then
    have synopkg && synopkg status silo 2>&1 | sed 's/^/synopkg: /'
    pid_file="$dsm_root/var/run/silo.pid"
    if [ ! -x "$dsm_root/var/run" ]; then
      echo "DSM run directory unavailable to this account; PID unknown"
    elif [ -r "$pid_file" ]; then
      # The package starts Silo through a loader. The PID alone cannot
      # establish process identity after a restart.
      dsm_pid="$(head -n 1 "$pid_file")"
      if [[ "$dsm_pid" =~ ^[1-9][0-9]*$ ]]; then
        echo "DSM recorded PID: $dsm_pid (verify with package status and health)"
      else
        echo "DSM silo.pid empty or invalid"
      fi
    else
      echo "DSM silo.pid missing or unreadable"
    fi
  elif have systemctl && systemctl cat "${service}.service" >/dev/null 2>&1; then
    systemctl show "${service}.service" \
      -p Id,User,Group,ActiveState,SubState,Result,ExecMainPID,ExecMainStatus,NRestarts,ActiveEnterTimestamp 2>/dev/null
  else
    echo "systemd unit ${service}.service: not found"
  fi
  # Omit command-line arguments so space-separated flags cannot expose secrets.
  ps -eo pid,user,pcpu,pmem,etime,comm 2>/dev/null \
    | awk 'NR==1 || $6 ~ /^silo(\.bin)?$/'
fi

section "Non-secret settings from .env"
if [ "$mode" = docker ]; then
  echo "(skipped: plain Docker mode)"
elif [ -f "$env_file" ] && [ -r "$env_file" ]; then
  echo "env file: $env_file"
  for k in SILO_OMNIBUS_IMAGE SILO_IMAGE MEDIA_ROOT MEDIA_CONTAINER_ROOT SILO_DATA_ROOT PORT JF_PORT ABS_PORT SILO_JELLYFIN_ENABLED SILO_AUDIOBOOKSHELF_ENABLED COMPOSE_FILE COMPOSE_PROFILES ENABLE_REDIS ENABLE_MEILISEARCH SILO_SEARCH_PROVIDER SILO_ARTWORK_STORAGE SILO_ARTWORK_PATH SILO_PLUGIN_CACHE_DIR SILO_TRANSCODE_DIR SILO_DOWNLOAD_ARTIFACT_DIR SILO_FFMPEG_PATH SILO_HW_ACCEL SILO_HW_DEVICE POSTGRES_TUNE POSTGRES_TUNE_MEMORY POSTGRES_TUNE_STORAGE SILO_MIGRATE_TIMEOUT MEILISEARCH_IMAGE MEILISEARCH_HOST MEILISEARCH_PORT; do
    v="$(env_value "$k")"
    [ -n "$v" ] && echo "$k=$v"
  done
  if grep -qE '^[[:space:]]*SECRET_KEY=.+' < "$env_file"; then echo "SECRET_KEY is set (value not shown)"; else echo "SECRET_KEY not found in this file; check other configuration sources"; fi
  grep -qE '^[[:space:]]*(MEILI_MASTER_KEY|SILO_MEILISEARCH_API_KEY)=.+' < "$env_file" && echo "Meilisearch key is set (value not shown)"
elif [ -n "$env_file" ]; then
  echo "($env_file missing or unreadable by $(id -un))"
else
  echo "(no readable settings file found; use --env-file for a native install)"
fi

section "Health and readiness on port $port"
if have curl; then
  printf 'health: '; curl -sS -m 5 "http://localhost:${port}/api/v1/health" || echo "(no response)"; echo
  printf 'ready:  '; curl -sS -m 5 "http://localhost:${port}/api/v1/ready" || echo "(no response)"; echo
else
  echo "curl not installed on the host; skipped"
fi

section "PostgreSQL and Redis"
if [ "$mode" = compose ]; then
  if [ -n "$(docker compose ps -q postgres 2>/dev/null)" ]; then
    docker compose exec -T postgres pg_isready </dev/null 2>&1
  else
    bundled_postgres
  fi
  if [ -n "$(docker compose ps -q redis 2>/dev/null)" ]; then
    printf 'redis: '; docker compose exec -T redis redis-cli ping </dev/null 2>&1
  else
    bundled_redis
  fi
elif [ "$mode" = docker ]; then
  if docker ps --format '{{.Names}}' | grep -qx 'Silo-PostgreSQL'; then
    docker exec Silo-PostgreSQL pg_isready </dev/null 2>&1
  else
    bundled_postgres
  fi
  bundled_redis
else
  if ! native_postgres; then
    echo "PostgreSQL: remote or unknown target; check /api/v1/ready and the configured database"
    [ -z "$pg_socket" ] || echo "Socket override skipped because the connection settings are ambiguous"
  fi
  case "$(env_value REDIS_URL)" in
    redis://127.0.0.1:6379)
      if have redis-cli; then redis-cli -h 127.0.0.1 -p 6379 ping 2>&1; else echo "redis-cli not installed"; fi ;;
    *) echo "Redis: check the configured service if enabled; skipping the default local probe" ;;
  esac
fi

section "Meilisearch (optional search engine)"
meili=""
if [ "$mode" = compose ]; then
  # Match the service by Compose label so the result does not depend on which
  # profiles are active in this shell (Meilisearch runs under `search`).
  project=""
  [ -n "$cid" ] && project="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$cid" 2>/dev/null)"
  [ -n "$project" ] && meili="$(docker ps -a -q --filter "label=com.docker.compose.project=$project" --filter label=com.docker.compose.service=meilisearch | head -n 1)"
elif [ "$mode" = docker ]; then
  meili="$(docker ps -a --format '{{.ID}} {{.Image}}' | awk '$2 ~ /meilisearch/ { print $1; exit }')"
fi
if [ "$mode" = native ]; then
  case "$(env_value SILO_MEILISEARCH_URL)" in
    http://127.0.0.1:7700)
      if have curl; then
        printf 'local Meilisearch: '; curl -sS -m 3 http://127.0.0.1:7700/health || echo "(no response)"; echo
      fi ;;
    *) echo "Check the configured search provider in Silo; skipping the default local probe" ;;
  esac
elif [ -z "$meili" ]; then
  echo "no separate Meilisearch container found (it can also run inside the Silo container; see Admin > Server > Search)"
else
  meili_name="$(docker inspect --format '{{.Name}}' "$meili" 2>/dev/null | sed 's#^/##')"
  docker inspect --format 'container={{.Name}} image={{.Config.Image}} state={{.State.Status}} restarts={{.RestartCount}} exit_code={{.State.ExitCode}} started={{.State.StartedAt}}' "$meili" | sed 's#container=/#container=#'
  if [ "$(docker inspect --format '{{.State.Running}}' "$meili" 2>/dev/null)" = true ]; then
    printf 'health inside its own container: '; docker exec "$meili" curl -sS -m 5 http://127.0.0.1:7700/health </dev/null 2>&1; echo
    meili_url="http://meilisearch:7700"
    [ "$mode" = compose ] || meili_url="http://${meili_name}:7700"
    printf 'reachable from Silo at %s: ' "$meili_url"; silo_exec curl -sS -m 5 "$meili_url/health" 2>&1; echo
    [ "$mode" = compose ] || echo "  (a container name only resolves on a shared Docker network; compare with the URL set in Silo)"
  fi
  echo "warnings and errors, last $since:"
  docker logs --since "$since" "$meili" 2>&1 | grep -E 'WARN|ERROR|required|incompatible' | tail -n 15 | redact
fi
echo "(Silo's own view: Admin > Server > Search > Search status)"

if [ "$mode" != native ]; then
  section "Inside the Silo container"
  media_root="$(env_value MEDIA_CONTAINER_ROOT)"
  # shellcheck disable=SC2016 # expanded by the container's shell, not this one
  silo_exec env SNAP_MEDIA="$media_root" sh -c '
    echo "media mounts:"
    for d in ${SNAP_MEDIA:-} /mnt/media /mnt/user/data; do
      [ -d "$d" ] || continue
      out=$(ls "$d" 2>&1 | head -n 20 | tr "\n" " ")
      echo "  $d: ${out:-(empty)}"
    done
    echo "GPU devices:"; ls -l /dev/dri 2>/dev/null || echo "  /dev/dri not present (no VA-API/QSV)"
    command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi --query-gpu=name,driver_version,utilization.gpu --format=csv,noheader 2>&1 | sed "s/^/  nvidia: /"
    ff=""
    for candidate in /opt/silo-ffmpeg/bin/ffmpeg /usr/lib/jellyfin-ffmpeg/ffmpeg "$(command -v ffmpeg 2>/dev/null)"; do
      if [ -n "$candidate" ] && [ -x "$candidate" ]; then ff="$candidate"; break; fi
    done
    echo "ffmpeg:"
    if [ -n "$ff" ]; then "$ff" -hide_banner -version 2>&1 | head -n 1 | sed "s/^/  /"; else echo "  ffmpeg not found"; fi
    echo "disk:"
    for d in /config/silo /config/postgres /var/lib/silo/artwork /var/lib/silo/plugins /var/lib/silo /tmp/silo-transcode; do
      [ -d "$d" ] && df -h "$d" 2>/dev/null | tail -n 1 | sed "s#^#  $d: #"
    done
  ' 2>&1
else
  section "Host media paths, permissions, FFmpeg, GPU, and disk"
  media_root="$(env_value MEDIA_ROOT)"
  echo "media paths:"
  if [ -n "$media_root" ]; then
    ls -ld -- "$media_root" 2>&1
    echo "Check read and traverse permissions as the Silo service account."
    if [ "$dsm" = true ] && have synoacltool; then
      if acl="$(synoacltool -get "$media_root" 2>/dev/null)"; then
        printf '%s\n' "$acl" | grep -F 'user:silo:' | sed 's/^/  synoacl: /'
        echo "Check effective access in DSM, including group and inherited permissions."
      else
        echo "  synoacl: could not read ACLs as the current account"
      fi
    fi
  else
    echo "  No MEDIA_ROOT found; verify the host paths in Admin > Libraries > Libraries."
  fi
  if [ "$dsm" = true ] && [ -d "$dsm_root/shares" ]; then
    echo "DSM package share links ($dsm_root/shares):"
    ls -la "$dsm_root/shares" 2>&1
  fi

  echo "GPU devices:"
  ls -l /dev/dri 2>/dev/null || echo "  /dev/dri not present (no VA-API/QSV)"
  have nvidia-smi && nvidia-smi --query-gpu=name,driver_version,utilization.gpu --format=csv,noheader 2>&1 | sed 's/^/  nvidia: /'

  echo "ffmpeg:"
  # Report configured paths without running programs named in an env file.
  ff="$(env_value SILO_FFMPEG_PATH)"
  if [ -z "$ff" ] && [ "$dsm" = true ]; then
    ff="$dsm_root/target/ffmpeg/bin/ffmpeg"
    echo "  package path: $ff"
  fi
  if [ -n "$ff" ]; then
    if [ -f "$ff" ] && [ -x "$ff" ]; then
      echo "  configured path is executable by the current account"
    else
      echo "  configured path missing or not executable by the current account"
    fi
  else
    for ff in /opt/silo-ffmpeg/bin/ffmpeg /usr/lib/jellyfin-ffmpeg/ffmpeg "$(command -v ffmpeg)"; do
      if [ -x "$ff" ]; then echo "  available: $ff"; break; fi
    done
    [ -n "$ff" ] || echo "  ffmpeg not found"
  fi

  echo "disk:"
  seen_dirs=" "
  package_var=""
  package_tmp=""
  if [ "$dsm" = true ]; then
    package_var="$dsm_root/var"
    package_tmp="$dsm_root/tmp"
  fi
  for d in "$(env_value SILO_ARTWORK_PATH)" "$(env_value SILO_PLUGIN_CACHE_DIR)" "$(env_value SILO_TRANSCODE_DIR)" "$package_var" "$package_tmp" /var/lib/silo /tmp/silo-transcode; do
    if [ -z "$d" ] || [ ! -d "$d" ]; then continue; fi
    case "$seen_dirs" in *" $d "*) continue ;; esac
    seen_dirs="${seen_dirs}${d} "
    printf '  %s: ' "$d"; df -h -- "$d" 2>/dev/null | tail -n 1
  done
fi

section "Resource use"
if [ "$mode" = compose ]; then
  # shellcheck disable=SC2046 # one argument per container ID
  docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(docker compose ps -q) 2>/dev/null
elif [ "$mode" = docker ]; then
  docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "$container" 2>/dev/null
else
  have free && free -h 2>/dev/null
fi

if [ "$mode" = native ] && [ -n "$log_file" ]; then
  section "Most frequent warning and error messages (last 5000 lines in $log_file)"
  if [ ! -f "$log_file" ] || [ ! -r "$log_file" ]; then
    echo "Log file unavailable to this account"
  fi
else
  section "Most frequent warning and error messages, last $since"
fi
# Works for both text (level=WARN msg="...") and JSON ("level":"WARN","msg":"...") logs.
silo_logs_since \
  | grep -E 'level=(WARN|ERROR)|"level":"(WARN|ERROR)"' \
  | sed -nE 's/.*level=(WARN|ERROR).* msg=("[^"]*"|[^ ]+).*/\1 \2/p; s/.*"level":"(WARN|ERROR)".*"msg":("[^"]*").*/\1 \2/p' \
  | sort | uniq -c | sort -rn | head -n 25 | redact
if [ "$mode" = compose ]; then
  echo "(counts; drill into one with: docker compose logs --since $since silo | grep -F '<message>')"
elif [ "$mode" = native ] && [ -n "$log_file" ]; then
  echo "(counts from the log file; --since applies only to Docker and the journal)"
elif [ "$mode" = native ]; then
  echo "(counts from the service journal)"
fi

section "Warnings and errors in the last $lines log lines (redacted)"
silo_logs_tail "$lines" | grep -iE 'level=(warn|error)|"level":"(warn|error)"|fatal|panic|failed|unreachable|refus|denied|required|bootstrap:|database pool:|loading settings:|log stream hub' | redact | tail -n 80

if [ "$dsm" = true ]; then
  pg_log="$dsm_root/var/logs/postgresql.log"
  section "Bundled PostgreSQL warnings and errors ($pg_log, redacted)"
  if [ -f "$pg_log" ] && pg_lines="$(tail -n 200 "$pg_log" 2>/dev/null)"; then
    pg_errors="$(printf '%s\n' "$pg_lines" | grep -iE 'FATAL|ERROR|PANIC|could not|permission denied' | redact | tail -n 30)"
    echo "${pg_errors:-(no errors in last 200 lines)}"
  else
    echo "PostgreSQL log unavailable to the current account"
  fi
fi

section "Last 30 log lines (redacted)"
silo_logs_tail 30 | redact

echo
echo "Snapshot finished. Review it for anything private before sharing it outside this machine."
