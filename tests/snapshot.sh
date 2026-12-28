#!/usr/bin/env bash
# Run from the repository root with bash tests/snapshot.sh.
set -eu
script="$PWD/skills/silo-troubleshooting/scripts/silo-snapshot.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir -p bin dsm/var/logs dsm/var/run dsm/target/ffmpeg/bin
touch dsm/target/ffmpeg/bin/ffmpeg
chmod +x dsm/target/ffmpeg/bin/ffmpeg
touch dsm/INFO
echo "$$" > dsm/var/run/silo.pid
echo 'ERROR from-package' > dsm/var/logs/postgresql.log
echo 'package-log' > dsm/var/logs/silo.log
cat >> dsm/var/logs/silo.log <<'LOG'
level=WARN msg="GET /api/v2/tv/live/s/fixture-grant.one/master.m3u8 503"
level=WARN msg="failed" key=snk1_3_fixture-node-key
{"level":"ERROR","msg":"failed","path":"\/api\/v2\/tv\/live\/s\/fixture-grant.two\/e\/1\/seg_1.ts","status":410}
LOG
printf 'PORT=18095\nDATABASE_URL=postgres://silo@/silo?host=%s/dsm/var/run\n' "$tmp" > dsm/var/.env
echo "MEDIA_ROOT=$tmp" >> dsm/var/.env

# Expose only text utilities and our own stand-ins for host services.
for tool in awk cut grep head sed sort tail tr uniq wc; do
  ln -s "$(command -v "$tool")" "bin/$tool"
done
cat > bin/stub <<'STUB'
#!/bin/bash
case "${0##*/}" in
  docker)
    case "$*" in
      'compose ps -a -q silo') [[ -e running ]] && echo container ;;
      'exec -u silo container pg_isready '*) echo 'rejecting connections'; exit 1 ;;
      'exec Silo redis-cli ping'|'exec container redis-cli ping') echo NOAUTH; exit 1 ;;
      *SNAP_MEDIA=*) echo "${*%% sh -c*}" ;;
    esac ;;
  pg_isready)
    [[ -z "${PGHOSTADDR:-}${PGSERVICE:-}" ]] || echo inherited-target
    echo "pg_isready $*" ;;
  curl|journalctl|redis-cli) echo "${0##*/} $*" ;;
  ffmpeg) echo 'ffmpeg fixture' ;;
  synoacltool) exit 1 ;;
  systemctl) exit 0 ;;
esac
STUB
chmod +x bin/stub
for tool in docker pg_isready curl journalctl redis-cli ffmpeg systemctl synoacltool date uname ls id ps df find; do
  ln -s stub "bin/$tool"
done

failed=0
check() {
  local expected=true
  [ "$1" = contains ] || expected=false
  local found=false
  if grep -Fq -- "$2" out; then found=true; fi
  if [ "$found" = "$expected" ]; then echo "--- PASS: $*"; else echo "--- FAIL: $*"; failed=1; fi
}
snapshot() {
  env -i PATH="$tmp/bin" PGHOSTADDR=127.0.0.2 PGSERVICE=fixture SILO_DSM_PKG_ROOT="$tmp/dsm" /bin/bash "$script" "$@" >out 2>&1
}
printf 'PORT=18111\nMEDIA_CONTAINER_ROOT=/test-media\n' > .env
snapshot --container Silo
check contains 'localhost:18111/api/v1/health'
check contains 'SNAP_MEDIA=/test-media'
check contains 'NOAUTH means'
check absent from-package
touch compose.yaml
snapshot || true
check contains 'No Compose service'
touch running
snapshot
check contains 'rejecting connections'
check contains 'NOAUTH means'
check absent 'redis off or stopped'
check absent from-package
rm compose.yaml running

snapshot
check contains 'mode: native'
check contains 'could not read ACLs'
check contains 'DSM recorded PID:'
check absent '(running)'
check contains 'localhost:18095/api/v1/ready'
check contains 'package-log'
check absent 'fixture-grant'
check absent 'fixture-node-key'
check contains 'GET /api/v2/tv/live/s/[REDACTED] 503'
check contains '[REDACTED]","status":410'
check contains 'target/ffmpeg/bin/ffmpeg'
check contains 'from-package'
check contains 'dsm/var/run -p 5432 -U silo'
echo 'DATABASE_URL=postgres://app@localhost:5544/silo' > service.env
echo 'REDIS_URL=redis://cache.example/0' >> service.env
snapshot --service other.service --env-file service.env
check contains 'journalctl -u other.service --no-pager'
check absent 'DSM package ('
check absent 'package-log'
check contains 'pg_isready -h localhost -p 5544 -U app'
check absent 'inherited-target'
check absent 'redis-cli '

echo 'DATABASE_URL=postgres:///silo?host=db.example' > service.env
snapshot --service other --env-file service.env
check absent 'pg_isready -h'
mkdir socket
echo "DATABASE_URL=postgres://app@/silo?host=$tmp%2Fsocket&port=5545" > service.env
snapshot --service other --env-file service.env
check contains '/socket -p 5545 -U app'
snapshot --pg-socket "$tmp/missing" --service other --env-file service.env
check contains 'readiness unknown'
check absent 'pg_isready -h'

echo 'DATABASE_URL=postgresql://localhost?sslmode=disable' > service.env
echo "SILO_FFMPEG_PATH=$tmp/bin/ffmpeg" >> service.env
echo 'SECRET_KEY=fixture_key' >> service.env
snapshot --service other --env-file service.env
check contains 'pg_isready -h localhost -p 5432 -U silo'
check absent 'fixture_key'
check absent 'ffmpeg fixture'
echo 'DATABASE_URL=host=localhost port=5546 user=app dbname=silo' > service.env
snapshot --service other --env-file service.env
check contains 'pg_isready -h localhost -p 5546 -U app'

echo 'DATABASE_URL=host=localhost port = 5546 user=app' > service.env
snapshot --service other --env-file service.env
check absent 'pg_isready -h localhost -p 5432'

rm dsm/var/logs/postgresql.log dsm/var/.env
snapshot --native
check absent 'pg_isready -h'
touch dsm/var/.env
snapshot --native
check contains 'dsm/var/run -p 5432 -U silo'
check contains 'PostgreSQL log unavailable'

if snapshot --container Silo --native; then
  echo "--- FAIL: incompatible modes accepted"
  failed=1
fi
check contains 'cannot be combined'
exit "$failed"
