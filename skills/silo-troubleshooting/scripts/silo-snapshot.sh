#!/usr/bin/env bash
# Read-only snapshot of a Silo deployment for troubleshooting.
#
# It never changes anything: no restarts, no writes, no database changes.
# It never prints SECRET_KEY, passwords, or the process/container environment.
#
# Usage:
#   silo-snapshot.sh                      # Docker Compose (from folder with docker-compose.yml), or Synology DSM if installed
#   silo-snapshot.sh --container Silo     # plain Docker / Unraid; give the Silo container name
#   silo-snapshot.sh --native             # native Linux binary, systemd unit, or Synology DSM .spk package
#   silo-snapshot.sh --service silo       # systemd unit name for native installs (implies --native; default: silo)
#   silo-snapshot.sh --env-file PATH      # .env file for native installs (implies --native)
#   silo-snapshot.sh --log-file PATH      # log file for native installs without journald (implies --native)
#   silo-snapshot.sh --pg-socket DIR      # PostgreSQL Unix-socket directory for native installs (implies --native)
#   silo-snapshot.sh --port 8090          # host port for the health checks (default: PORT from .env, else 8090)
#   silo-snapshot.sh --lines 300          # how many recent log lines to show errors from (default 400)
#   silo-snapshot.sh --since 24h          # window for the message-frequency summary (default 6h)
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

section() { printf '\n===== %s =====\n' "$1"; }

# Mask credentials that can appear in log lines. Silo already redacts known
# secret fields before logging; this is a second net, not a guarantee.
redact() {
  sed -E \
    -e 's#(postgres(ql)?|rediss?)://[^@/[:space:]]+@#\1://[REDACTED]@#g' \
    -e 's#([Bb][Ee][Aa][Rr][Ee][Rr] )[A-Za-z0-9._~+/=-]+#\1[REDACTED]#g' \
    -e 's#sa_[A-Za-z0-9_-]{8,}#sa_[REDACTED]#g' \
    -e 's#([A-Za-z_-]*([Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Tt][Oo][Kk][Ee][Nn]|[Aa][Pp][Ii]_?[Kk][Ee][Yy]|[Mm][Aa][Ss][Tt][Ee][Rr]_?[Kk][Ee][Yy])[A-Za-z_-]*=)("?)[^[:space:]",&]+#\1\3[REDACTED]#g' \
    -e 's#([A-Za-z_-]*([Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Tt][Oo][Kk][Ee][Nn]|[Aa][Pp][Ii]_?[Kk][Ee][Yy]|[Mm][Aa][Ss][Tt][Ee][Rr]_?[Kk][Ee][Yy])[A-Za-z_-]*"[[:space:]]*:[[:space:]]*")[^"]+#\1[REDACTED]#g'
}

# Read one non-secret key from an env file without sourcing it.
env_value() {
  local f="${2:-$env_file}"
  [ -n "$f" ] && [ -r "$f" ] || return 0
  grep -E "^[[:space:]]*$1=" "$f" | tail -n 1 | cut -d= -f2- | tr -d '\r' | sed -E 's/^["'\'']//; s/["'\'']$//'
}

# Extract only a local Unix-socket directory (?host=/... or keyword host=/...)
# from DATABASE_URL in an env file, never echoing credentials or remote hosts.
pg_socket_from_env() {
  local f="$1" raw sock
  if [ -z "$f" ] || [ ! -r "$f" ]; then return 0; fi
  raw="$(grep -E '^[[:space:]]*DATABASE_URL=' "$f" | tail -n 1 | cut -d= -f2- | tr -d '\r' | sed -E 's/^["'\'']//; s/["'\'']$//')"
  [ -n "$raw" ] || return 0
  sock="$(printf '%s\n' "$raw" | sed -nE 's/.*([?&]|[[:space:]]|^)host=([^&[:space:]'\''"]+).*/\2/p' | sed -E 's#%2[Ff]#/#g')"
  case "$sock" in
    /*) printf '%s\n' "$sock" ;;
  esac
}

# Return 0 when DATABASE_URL explicitly targets a remote TCP host (neither a
# local Unix socket nor localhost / 127.0.0.1 / ::1), without printing the host.
pg_is_remote_in_env() {
  local f="$1" raw host
  if [ -z "$f" ] || [ ! -r "$f" ]; then return 1; fi
  raw="$(grep -E '^[[:space:]]*DATABASE_URL=' "$f" | tail -n 1 | cut -d= -f2- | tr -d '\r' | sed -E 's/^["'\'']//; s/["'\'']$//')"
  [ -n "$raw" ] || return 1
  if [ -n "$(pg_socket_from_env "$f")" ]; then return 1; fi
  case "$raw" in
    postgres://*|postgresql://*)
      host="$(printf '%s\n' "$raw" | sed -E 's#^postgres(ql)?://##; s#[/?].*##; s#^.*@##')"
      case "$host" in
        \[*\]:*) host="${host%%]:*}]";;
        \[*\]) ;;
        *:*) host="${host%%:*}" ;;
      esac
      ;;
    *)
      host="$(printf '%s\n' "$raw" | sed -nE 's/.*([[:space:]]|^)host=([^[:space:]'\''"]+).*/\2/p')"
      ;;
  esac
  case "$host" in
    ""|/*|localhost|127.*|"[::1]"|"::1") return 1 ;;
    *) return 0 ;;
  esac
}

pg_user_from_env() {
  local f="$1" raw usr
  if [ -z "$f" ] || [ ! -r "$f" ]; then return 0; fi
  raw="$(grep -E '^[[:space:]]*DATABASE_URL=' "$f" | tail -n 1 | cut -d= -f2- | tr -d '\r' | sed -E 's/^["'\'']//; s/["'\'']$//')"
  [ -n "$raw" ] || return 0
  usr="$(printf '%s\n' "$raw" | sed -nE 's#^postgres(ql)?://([^:@/?[:space:]]+)[:@].*#\2#p')"
  [ -n "$usr" ] || usr="$(printf '%s\n' "$raw" | sed -nE 's/.*([[:space:]]|^)user=([^[:space:]'\''"]+).*/\2/p')"
  case "$usr" in
    [A-Za-z0-9_.-]*) printf '%s\n' "$usr" ;;
  esac
}

have() { command -v "$1" >/dev/null 2>&1; }

dsm=false
if [ -d "$dsm_root" ] && { [ -f "$dsm_root/INFO" ] || [ -x "$dsm_root/target/bin/silo" ]; }; then
  dsm=true
fi

has_native_hint() {
  local unit="${service:-silo}"
  unit="${unit%.service}"
  [ "$dsm" = true ] && return 0
  have systemctl && systemctl cat "${unit}.service" >/dev/null 2>&1 && return 0
  have pgrep && pgrep -x silo >/dev/null 2>&1 && return 0
  return 1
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
  if has_native_hint; then
    mode="native"
  else
    echo "docker is not installed or not on PATH, and no native Silo service or Synology DSM package was detected." >&2
    echo "If Silo runs directly on this host, re-run with --native (and --env-file / --log-file / --service if custom)." >&2
    exit 1
  fi
else
  compose_out="$(docker compose ps -a -q silo 2>&1)"
  compose_rc=$?
  if [ "$compose_rc" -ne 0 ] || [ -z "$compose_out" ]; then
    if [ ! -f docker-compose.yml ] && [ ! -f compose.yml ] && [ "$dsm" = true ]; then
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

if [ "$mode" = compose ] && [ -z "$env_file" ] && [ -f .env ]; then
  env_file=".env"
elif [ "$mode" = native ]; then
  if [ -z "$env_file" ]; then
    for candidate in .env "$dsm_root/var/.env" /etc/silo/silo.env /etc/default/silo; do
      if [ -f "$candidate" ]; then
        env_file="$candidate"
        break
      fi
    done
  fi
  [ -n "$service" ] || service="silo"
  if [ -z "$log_file" ] && [ -f "$dsm_root/var/logs/silo.log" ]; then
    log_file="$dsm_root/var/logs/silo.log"
  fi
fi

silo_exec() {
  # </dev/null: when this script is piped to `bash -s`, exec would otherwise
  # swallow the rest of the script from stdin.
  if [ "$mode" = compose ]; then
    docker compose exec -T silo "$@" </dev/null
  elif [ "$mode" = docker ]; then
    docker exec "$container" "$@" </dev/null
  else
    "$@" </dev/null
  fi
}

silo_logs_since() {
  if [ "$mode" = compose ]; then
    docker compose logs --no-color --since "$since" silo 2>&1
  elif [ "$mode" = docker ]; then
    docker logs --since "$since" "$container" 2>&1
  elif [ -n "$log_file" ]; then
    if [ -r "$log_file" ]; then tail -n 5000 "$log_file" 2>&1; else echo "(cannot read $log_file; check permissions)"; fi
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
    if [ -r "$log_file" ]; then tail -n "$n" "$log_file" 2>&1; else echo "(cannot read $log_file; check permissions)"; fi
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
  if [ -r "$dsm_root/INFO" ]; then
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
    if [ -r "$pid_file" ]; then
      dsm_pid="$(tr -d '[:space:]' < "$pid_file")"
      if [ -n "$dsm_pid" ] && kill -0 "$dsm_pid" 2>/dev/null; then
        echo "DSM silo.pid: $dsm_pid (running)"
      else
        echo "DSM silo.pid: ${dsm_pid:-empty} (stale or process not visible to $(id -un))"
      fi
    elif [ -e "$pid_file" ]; then
      echo "DSM silo.pid exists at $pid_file (not readable by $(id -un))"
    else
      echo "DSM silo.pid not present at $pid_file"
    fi
  fi
  if have systemctl && systemctl cat "${service}.service" >/dev/null 2>&1; then
    # Never print Environment or EnvironmentFiles contents; pick safe properties only.
    systemctl show "${service}.service" \
      -p Id,User,Group,ActiveState,SubState,Result,ExecMainPID,ExecMainStatus,NRestarts,ActiveEnterTimestamp 2>/dev/null
  elif [ "$dsm" = false ]; then
    echo "systemd unit ${service}.service: not found"
  fi
  # Omit command-line arguments so space-separated flags cannot expose secrets.
  ps -eo pid,user,pcpu,pmem,etime,comm 2>/dev/null \
    | awk 'NR==1 || $6 ~ /^silo(\.bin)?$/'
fi

section "Non-secret settings from .env"
if [ -n "$env_file" ] && [ -r "$env_file" ]; then
  echo "env file: $env_file"
  for k in SILO_OMNIBUS_IMAGE SILO_IMAGE MEDIA_ROOT MEDIA_CONTAINER_ROOT SILO_DATA_ROOT PORT JF_PORT ABS_PORT SILO_JELLYFIN_ENABLED SILO_AUDIOBOOKSHELF_ENABLED COMPOSE_FILE COMPOSE_PROFILES ENABLE_REDIS ENABLE_MEILISEARCH SILO_SEARCH_PROVIDER SILO_ARTWORK_STORAGE SILO_ARTWORK_PATH SILO_PLUGIN_CACHE_DIR SILO_TRANSCODE_DIR SILO_DOWNLOAD_ARTIFACT_DIR SILO_FFMPEG_PATH SILO_HW_ACCEL SILO_HW_DEVICE POSTGRES_TUNE POSTGRES_TUNE_MEMORY POSTGRES_TUNE_STORAGE SILO_MIGRATE_TIMEOUT MEILISEARCH_IMAGE MEILISEARCH_HOST MEILISEARCH_PORT; do
    v="$(env_value "$k")"
    [ -n "$v" ] && echo "$k=$v"
  done
  if grep -qE '^[[:space:]]*SECRET_KEY=.+' "$env_file"; then echo "SECRET_KEY is set (value not shown)"; else echo "SECRET_KEY is NOT set in $env_file"; fi
  grep -qE '^[[:space:]]*(MEILI_MASTER_KEY|SILO_MEILISEARCH_API_KEY)=.+' "$env_file" && echo "Meilisearch key is set (value not shown)"
elif [ -n "$env_file" ] && [ -e "$env_file" ]; then
  echo "($env_file exists but is not readable by $(id -un))"
else
  echo "(skipped: no readable .env found)"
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
  elif [ -n "$cid" ] && docker exec "$cid" pg_isready -q </dev/null 2>/dev/null; then
    docker exec "$cid" pg_isready </dev/null 2>&1
  else
    echo "no running bundled postgres service (external database, or it is stopped)"
  fi
  if [ -n "$(docker compose ps -q redis 2>/dev/null)" ]; then
    printf 'redis: '; docker compose exec -T redis redis-cli ping </dev/null 2>&1
  elif [ -n "$cid" ] && docker exec "$cid" sh -c 'command -v redis-cli >/dev/null 2>&1' </dev/null 2>/dev/null; then
    printf 'redis: '; docker exec "$cid" redis-cli ping </dev/null 2>&1 || echo "(bundled redis off or stopped)"
  else
    echo "no running bundled redis service (external Redis, or it is stopped)"
  fi
elif [ "$mode" = docker ]; then
  if docker ps --format '{{.Names}}' | grep -qx 'Silo-PostgreSQL'; then
    docker exec Silo-PostgreSQL pg_isready </dev/null 2>&1
  elif [ -n "$cid" ] && docker exec "$cid" pg_isready -q </dev/null 2>/dev/null; then
    docker exec "$cid" pg_isready </dev/null 2>&1
  else
    echo "no running container named Silo-PostgreSQL; check the database container by hand"
  fi
  echo "Redis: check it with: docker exec <redis-container> redis-cli ping"
else
  remote_pg=false
  if [ -z "$pg_socket" ] && pg_is_remote_in_env "$env_file"; then
    remote_pg=true
  fi
  [ -n "$pg_socket" ] || [ "$remote_pg" = true ] || pg_socket="$(pg_socket_from_env "$env_file")"
  if [ -z "$pg_socket" ] && [ "$remote_pg" = false ]; then
    for sock_dir in "$dsm_root/var/run" /run/postgresql /var/run/postgresql /tmp; do
      if [ -e "$sock_dir/.s.PGSQL.5432" ]; then
        pg_socket="$sock_dir"
        break
      fi
    done
    [ -z "$pg_socket" ] && [ "$dsm" = true ] && pg_socket="$dsm_root/var/run"
  fi
  pg_isready_bin=""
  for candidate in "$dsm_root/target/pgsql/usr/lib/postgresql/18/bin/pg_isready" "$(command -v pg_isready 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      pg_isready_bin="$candidate"
      break
    fi
  done
  if [ -z "$pg_isready_bin" ]; then
    for candidate in /usr/lib/postgresql/*/bin/pg_isready; do
      if [ -x "$candidate" ]; then pg_isready_bin="$candidate"; break; fi
    done
  fi
  if [ "$remote_pg" = true ]; then
    echo "PostgreSQL: DATABASE_URL targets a remote host (skipping local socket probe; check /api/v1/ready and the database host)"
  elif [ -n "$pg_socket" ]; then
    echo "PostgreSQL Unix-socket directory: $pg_socket"
    if [ -d "$pg_socket" ]; then
      ls -ld "$pg_socket" 2>&1
      found_sock=false
      for sf in "$pg_socket"/.s.PGSQL.*; do
        [ -e "$sf" ] || continue
        found_sock=true
        ls -l "$sf" 2>&1
      done
      [ "$found_sock" = true ] || echo "  no .s.PGSQL.* socket file visible in $pg_socket"
    else
      echo "  socket directory does not exist"
    fi
    if [ -n "$pg_isready_bin" ]; then
      pg_user="$(pg_user_from_env "$env_file")"
      [ -n "$pg_user" ] || pg_user="silo"
      pg_env=()
      if [ "$dsm" = true ] && [ -d "$dsm_root/target/pgsql/usr/lib/postgresql/18/lib" ]; then
        pg_env=(env "LD_LIBRARY_PATH=$dsm_root/target/pgsql/usr/lib/postgresql/18/lib:$dsm_root/target/runtime/lib")
      fi
      printf '  pg_isready: '
      "${pg_env[@]}" "$pg_isready_bin" -h "$pg_socket" -U "$pg_user" 2>&1
    else
      echo "  pg_isready not found on host"
    fi
  elif [ -n "$pg_isready_bin" ]; then
    pg_user="$(pg_user_from_env "$env_file")"
    [ -n "$pg_user" ] || pg_user="silo"
    printf 'PostgreSQL (localhost TCP): '
    "$pg_isready_bin" -h 127.0.0.1 -U "$pg_user" 2>&1
  else
    echo "pg_isready not installed and no local PostgreSQL Unix socket detected"
  fi
  if [ "$(env_value ENABLE_REDIS)" = "false" ]; then
    echo "Redis: disabled in .env (ENABLE_REDIS=false)"
  elif have redis-cli; then
    printf 'redis: '; redis-cli ping 2>&1 || true
  else
    echo "Redis: redis-cli not on PATH (check REDIS_URL host if configured)"
  fi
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
  if [ "$(env_value SILO_SEARCH_PROVIDER)" = "meilisearch" ] || [ "$(env_value ENABLE_MEILISEARCH)" = "true" ]; then
    if have curl; then
      printf 'local Meilisearch (127.0.0.1:7700): '; curl -sS -m 3 http://127.0.0.1:7700/health || echo "(no response on localhost:7700; may run on another host)"; echo
    fi
  else
    echo "no local Meilisearch enabled in .env (Silo uses PostgreSQL search unless configured in Admin)"
  fi
elif [ -z "$meili" ]; then
  echo "no Meilisearch container found (Silo uses PostgreSQL search unless it points at a Meilisearch elsewhere)"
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
echo "(Silo's own view: Admin > Server > Search, or Admin > Settings > Library & Metadata > Search status)"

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
  checked_media=false
  for d in "$media_root" /mnt/media; do
    if [ -z "$d" ] || [ ! -e "$d" ]; then continue; fi
    checked_media=true
    ls -ld "$d" 2>&1
    if [ -r "$d" ] && [ -x "$d" ]; then
      count="$(find "$d" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d '[:space:]')"
      echo "  readable by $(id -un): yes (${count} top-level entries)"
    else
      echo "  readable by $(id -un): NO (permission denied)"
    fi
    if have synoacltool; then
      syno_silo_acl="$(synoacltool -get "$d" 2>/dev/null | grep -E 'user:silo:|group:administrators:|everyone:' || true)"
      if [ -n "$syno_silo_acl" ]; then
        printf '%s\n' "$syno_silo_acl" | sed 's/^/  synoacl: /'
      else
        echo "  synoacl: no explicit 'user:silo' entry on $d (grant Read only to System internal user 'silo' in DSM Shared Folder permissions)"
      fi
    fi
  done
  if [ -d "$dsm_root/shares" ]; then
    echo "DSM package share links ($dsm_root/shares):"
    ls -la "$dsm_root/shares" 2>&1
  fi
  [ "$checked_media" = true ] || echo "  (no MEDIA_ROOT or /mnt/media path found on disk)"

  echo "GPU devices:"
  ls -l /dev/dri 2>/dev/null || echo "  /dev/dri not present (no VA-API/QSV)"
  have nvidia-smi && nvidia-smi --query-gpu=name,driver_version,utilization.gpu --format=csv,noheader 2>&1 | sed 's/^/  nvidia: /'

  ff_cfg="$(env_value SILO_FFMPEG_PATH)"
  ff=""
  for candidate in "$ff_cfg" /opt/silo-ffmpeg/bin/ffmpeg "$dsm_root/target/ffmpeg/bin/ffmpeg" /usr/lib/jellyfin-ffmpeg/ffmpeg "$(command -v ffmpeg 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then ff="$candidate"; break; fi
  done
  echo "ffmpeg:"
  if [ -n "$ff" ]; then
    ff_env=()
    if [ "$dsm" = true ] && [ -d "$dsm_root/target/runtime/lib" ]; then
      ff_env=(env "LD_LIBRARY_PATH=$dsm_root/target/runtime/lib")
    fi
    echo "  path: $ff"
    "${ff_env[@]}" "$ff" -hide_banner -version 2>&1 | head -n 1 | sed 's/^/  /'
  else
    echo "  ffmpeg not found"
  fi

  echo "disk:"
  seen_dirs=" "
  for d in "$(env_value SILO_ARTWORK_PATH)" "$(env_value SILO_PLUGIN_CACHE_DIR)" "$(env_value SILO_TRANSCODE_DIR)" "$dsm_root/var" "$dsm_root/tmp" /var/lib/silo /tmp/silo-transcode; do
    if [ -z "$d" ] || [ ! -d "$d" ]; then continue; fi
    case "$seen_dirs" in *" $d "*) continue ;; esac
    seen_dirs="${seen_dirs}${d} "
    df -h "$d" 2>/dev/null | tail -n 1 | sed "s#^#  $d: #"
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
  section "Most frequent warning and error messages (recent lines in $log_file)"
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
  echo "(counts; drill into one with: grep -F '<message>' '$log_file' | tail -n 40)"
elif [ "$mode" = native ]; then
  echo "(counts; drill into one with: journalctl -u ${service}.service --since -${since#-} --no-pager | grep -F '<message>')"
fi

section "Warnings and errors in the last $lines log lines (redacted)"
silo_logs_tail "$lines" | grep -iE 'level=(warn|error)|"level":"(warn|error)"|fatal|panic|failed|unreachable|refus|denied|required|bootstrap:|database pool:|loading settings:|log stream hub' | redact | tail -n 80

if [ "$dsm" = true ] && [ -r "$dsm_root/var/logs/postgresql.log" ]; then
  section "Bundled PostgreSQL warnings and errors ($dsm_root/var/logs/postgresql.log, redacted)"
  tail -n 200 "$dsm_root/var/logs/postgresql.log" 2>&1 | grep -iE 'FATAL|ERROR|PANIC|could not|permission denied' | redact | tail -n 30 || echo "(no errors in last 200 lines)"
fi

section "Last 30 log lines (redacted)"
silo_logs_tail 30 | redact

echo
echo "Snapshot finished. Review it for anything private before sharing it outside this machine."
