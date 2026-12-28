# Startup failures, database, Redis, and storage

Use this when the Silo container or service exits, restarts in a loop, stays
`unhealthy`, or `/api/v1/ready` fails.

## First look

```sh
docker compose ps -a
docker compose logs --tail 200 silo
# Only when the services run in separate containers:
docker compose logs --tail 50 postgres
docker compose logs --tail 50 redis
```

Plain Docker or Unraid: `docker ps -a`, then `docker logs --tail 200 <silo-container>`.

Native Linux (`systemd`): run `systemctl show silo.service -p User,Group,ActiveState,SubState,Result,ExecMainStatus`.
Use the snapshot with `--service silo` for recent journal entries.

Community Synology DSM package: run `synopkg status silo`. Use the snapshot
with `--native` for the package logs. An ordinary SSH account may lack
access to the settings, PID, logs, or socket. Report those checks as
unavailable and use Silo’s readiness endpoint.

Never run `logs -f` or `journalctl -f` (follow) from the agent's shell; it
never returns. Use `--since 5m` (`--since -5m` with `journalctl`) and repeat,
or ask the user to run the follow command in their own terminal.

Read from the **first** error, not the last. A restart loop repeats the same
failure; find the line with a fatal message.

## What stops Silo from starting

| Message (after the timestamp) | Meaning | Safe fix |
|---|---|---|
| Compose: `required variable SECRET_KEY is missing a value` or `required variable MEDIA_ROOT is missing a value` | `.env` lacks the variable, or Compose is run from the wrong directory | Run from the directory with `.env`. New install: add the value. Existing install: put back the original `SECRET_KEY` from the user's records. |
| `Bind for 0.0.0.0:8096 failed: port is already allocated` (or 8090, 13378) | Another program (often Jellyfin) uses the port | Change the published host port (`PORT`, `JF_PORT`, or `ABS_PORT`) or remove an unused mapping. Docker reserves these ports before Silo starts. |
| `bootstrap: DATABASE_URL is required (set in .env or environment)` | No database URL (Unraid, custom Compose, native binary) | Set it for a separate database or a native install. The Docker image sets it by itself for the bundled database. |
| `bootstrap: SECRET_KEY is required (>=32 chars); generate one with: openssl rand -base64 48` | Key missing or shorter than 32 characters | New install: generate one. **Existing install: restore the original key. Never generate a new one.** |
| `loading settings: decrypt setting "...": secret: authenticate ciphertext: ...` | `SECRET_KEY` does not match this database (key changed, or a database backup restored with a different key) | Put back the key this database was created with. Never delete or rename the setting rows. |
| `database pool: ...` | Wrong host, socket path, password, or database name; PostgreSQL not ready | See "Check the database URL safely" and "Unix-socket PostgreSQL" below, then the PostgreSQL logs. |
| `failed to run migrations: ... the backup before database migrations ... so the migrations did not run` | Silo could not back up the database before an upgrade, so it stopped without migrating | Fix the cause named in the message. See "Silo's own backups" in `upgrades-and-rollback.md`. |
| Any other `failed to run migrations: ...` | A migration failed or timed out | See "Migration failures". Do not keep restarting. |
| `log stream hub start: ...` (often `connection refused`) | The log stream could not start | If the error names Redis, check the configured service. An explicit `REDIS_URL` or `REDIS_URL_FILE` takes precedence over the bundle switch. Native Silo can also use saved Redis settings. |
| `MODE=proxy needs SILO_CORE_URL and SILO_NODE_KEY ...`, `SILO_CORE_URL is required: ...` or `SILO_NODE_KEY is required: ...` | A proxy or transcode node lacks the main server's URL or its own key | Set both on the node. See "Proxy and transcode nodes" in `playback-and-transcoding.md`. |
| `invalid SILO_TRUSTED_PROXIES: ...` | Malformed CIDR list in the environment | Fix or remove the variable. |
| `preload enabled plugins: ...` | An enabled plugin could not be loaded | See `plugins.md`. |

On a successful start the log shows `connected to PostgreSQL`, then
migration output, then the HTTP listeners.

On Unraid with separate services, start PostgreSQL and any configured
Redis service before Silo. The bundled image manages its own startup order.

## Check the database URL safely

Have the operator check the host or socket directory, port and database
name locally. Keep the entire connection string private. If the deployment
uses `DATABASE_URL_FILE`, leave the file contents private too. Use
`/api/v1/ready` and the snapshot’s local probe to compare what Silo sees
with what the current shell can reach.

Common mistakes:

- On Unraid's default bridge network, containers cannot reach each other by
  name. Use the server's LAN IP, not `postgres`.
- A password with `@`, `:`, `/`, `#`, or `%` must be percent-encoded in the URL.
- The advanced Compose file builds the URL from the PostgreSQL settings.
  Setting `DATABASE_URL` in `.env` alone does not override that mapping.

### Unix-socket PostgreSQL (native Linux and Synology DSM)

The community DSM package uses a private PostgreSQL 18 socket under
`/var/packages/silo/var/run`. Its database listens only on that socket.
A TCP response on port 5432 can come from another database on the NAS.
The package account owns the `0700` socket directory. The `-U` option
selects a database role and does not grant filesystem access.

Check the configured directory and port. On Linux, for example:

```sh
ls -ld /run/postgresql
ls -l /run/postgresql/.s.PGSQL.5432
pg_isready -h /run/postgresql -p 5432 -U silo -d postgres
```

On DSM, only from a shell that already has access to the package socket:

```sh
/var/packages/silo/target/pgsql/usr/lib/postgresql/18/bin/pg_isready -h /var/packages/silo/var/run -U silo -d postgres
```

- `dial unix .../.s.PGSQL.5432: connect: no such file or directory`: PostgreSQL
  is stopped, still starting recovery, or listening in a different
  `unix_socket_directories` path. Check `postgresql.log` (on DSM:
  `/var/packages/silo/var/logs/postgresql.log`) for a stale `postmaster.pid`,
  full volume, or shared-memory error.
- `dial unix .../.s.PGSQL.5432: connect: permission denied`: check which
  account made the connection and whether it can traverse the directory
  and access the socket. Keep the private directory permissions intact.
  PostgreSQL checks `pg_hba.conf` only after the connection reaches it.
  A peer authentication failure is a separate error.

## Health and readiness

Use the configured host port. A native binary defaults to 8080. The
standard Docker and community DSM installations default to 8090.

```sh
curl -fsS http://localhost:8090/api/v1/health   # process is up
curl -sS -w '\nHTTP %{http_code}\n' http://localhost:8090/api/v1/ready   # plus PostgreSQL (and S3 if configured)
```

- `ready` returns 503 with `"status":"error"` when PostgreSQL is unreachable,
  or `"status":"shutting_down"` while Silo is stopping.
- `ready` returns 200 with `"status":"degraded"` when artwork or S3 storage
  fails its probe. The server works, but images may be missing.
- `ready` writes a small test file to local artwork storage. If that disk may
  be unmounted, check the mount first.
- The Docker healthcheck calls `/api/v1/health` inside the container on port
  8080.

## Migration failures

- A long migration is not a failure. Silo holds a database lock and does not
  open its HTTP port until migrations finish, so `docker ps` can show
  `unhealthy` while it works. Check progress with
  `docker compose logs --since 5m silo`. **Never restart during a migration.**
- Timeout: migrations stop after 20 minutes by default. The user can set
  `SILO_MIGRATE_TIMEOUT=60m` (or `0` for no limit) and start again.
- Disk: some migrations rewrite whole tables and need free space for a second
  copy. Check `df -h` on the PostgreSQL data path.
- Data-integrity migrations can refuse to apply when they find orphaned rows,
  and roll themselves back. The error names the table. Stop and help the user
  report it (see `bug-reports-and-feature-requests.md`). Do not delete rows to get past it.
- To list the latest applied migrations, run this query the way "PostgreSQL
  checks" below shows for the installation:

  ```sql
  select version_id, tstamp from public.goose_db_version where is_applied and version_id > 0 order by id desc limit 10;
  ```

  Do not use `--migrate-status` instead. It can write migration records, and
  passing it to `docker compose run silo` starts a second Silo.

## PostgreSQL checks

For a separate Compose database, these commands only read:

```sh
docker compose exec postgres pg_isready -U silo
docker compose exec postgres psql -U silo -d silo -c "select version();"
docker compose exec postgres psql -U silo -d silo -c "select count(*) from pg_stat_activity;"
docker compose exec postgres psql -U silo -d silo -c "select pg_size_pretty(pg_database_size(current_database()));"
```

Unraid: `docker exec -i Silo-PostgreSQL psql -U silo -d silo -c "..."`.
Bundled image: `docker compose exec -T -u silo silo psql -h /run/postgresql -U silo -d silo -c "..."`.
Unix-socket native / Synology DSM: pass `-h <socket-dir>` to `psql` (on DSM,
only with package access, use `/var/packages/silo/target/pgsql/usr/lib/postgresql/18/bin/psql -h /var/packages/silo/var/run -U silo -d silo`).

Limit queries to counts, sizes, and status. Do not select rows from tables
that hold people's data (`users`, sessions, API keys, settings). Any statement
that writes (`UPDATE`, `DELETE`, `DROP`, `ALTER`, `TRUNCATE`, `INSERT`) is for
the user to run in their own terminal after a verified backup. Show it and
explain it; do not run it.

### PostgreSQL auto-tuning

With `POSTGRES_TUNE=auto` (the Compose default), Silo writes tuning values into
PostgreSQL with `ALTER SYSTEM`. Settings that need a PostgreSQL restart are
logged by name on every Silo start until PostgreSQL restarts. That warning is
harmless. The fix, during a quiet window, is a change that needs approval:

```sh
docker compose restart postgres silo   # separate services
docker compose restart silo            # bundled PostgreSQL
```

For an external or managed database, set `POSTGRES_TUNE=off`.

## Redis checks

```sh
docker compose exec redis redis-cli ping    # separate service
docker compose exec silo redis-cli ping     # bundled Redis when enabled
```

Expect `PONG` on a service without authentication. A `NOAUTH` response
means Redis answered and requires authentication. This is expected when
the bundled service allows node access. Keep credentials private.

Redis holds coordination and cache data, not the catalog. Restarting it does
not lose library data, but it can briefly interrupt playback and live updates,
so pick a quiet moment.

## Artwork and S3 storage

- `blob storage unavailable; readiness will retry` means the artwork store
  failed its startup probe. Check the bucket endpoint, credentials, and clock
  skew, or the local artwork directory's permissions.
- `recorded storage location no longer matches this process` or
  `private storage identity mismatch: ...` means the bucket, endpoint, or path
  was edited on an existing install. Put the old values back. Moving storage
  happens through **Admin > Server > Storage**.

## Container resources

```sh
docker stats --no-stream
df -h
docker inspect --format 'oom_killed={{.State.OOMKilled}} restarts={{.RestartCount}}' <container>
```

Always pass `--format` to `docker inspect`. Without it, it prints the
container's environment, including secrets.
