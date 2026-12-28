# Upgrades and rollback

Read this when the user is upgrading, downgrading, or recovering from a failed
upgrade.

## Backups are the user's job

Silo runs on too many kinds of setups (Compose, Unraid, Kubernetes, managed
databases, NAS snapshots, VM snapshots) for this skill to prescribe a backup
method. Do not write backup or restore commands for the user. Tell them to
back up with the tools they already use, and to check that the backup can be
restored.

A usable Silo backup covers:

- The PostgreSQL database.
- The `SECRET_KEY`, kept separately from the database backup. Without the same
  key, Silo refuses to start on a restored database.
- The deployment configuration (Compose files and `.env`, container templates,
  or manifests).
- Local artwork, if artwork is stored on disk rather than S3.

Redis, the transcode directory, and the plugin cache rebuild themselves and do
not need backing up.

### Silo's own backups

Recent builds back up the database nightly and again at startup before
applying migrations (**Admin > Server > Backups**). These do not replace the
backup above: by default they sit in Silo's own storage, often on the same disk
as the database, without the `SECRET_KEY` or the deployment configuration.

**If the backup before migrations fails, Silo refuses to start** and nothing
is migrated. The log gives the cause, usually a full disk, a destination that
cannot be reached, or a missing or outdated `pg_dump` on a native install. Fix
it and start again.

`NOT taking a backup before database migrations` in the log means Silo went on
without one; the same line gives the reason. If user data is still in SQLite,
back up that file separately. `new database; no backup before migrations` on an
existing server means Silo is on the wrong, empty database; see "First-run
setup appears after an update" below.

Three variables turn this backup off. Each needs a separate, checked backup
first:

- `SILO_SKIP_BACKUP_BEFORE_MIGRATE=true` skips it on every start while it is
  set. Remove it straight after the approved start.
- `SILO_BACKUP_BEFORE_UPGRADE=false` skips it on every upgrade.
- `SILO_BACKUP_ENABLED=false` turns off the nightly backups too.

Silo saves the last two, so deleting them does not turn backups on again.
Before the next upgrade, remove `SILO_SKIP_BACKUP_BEFORE_MIGRATE`, set the other
two to `true`, recreate the container on the **same** build, and check that
**Nightly backups** and **Back up before upgrades** are on.

## Before an upgrade

1. Confirm the user has a backup from today that they have checked.
2. Note the build that is running now; it is needed to roll back. The admin
   sidebar shows it, and with Compose the image digest is:

   ```sh
   docker image inspect --format '{{join .RepoDigests " "}}' \
     "$(docker inspect --format '{{.Image}}' "$(docker compose ps -q silo)")"
   ```

   Published images carry `build-N` tags, so the build number maps to
   `ghcr.io/silo-server/silo-server:build-N`. `latest` does not identify a
   build. If the noted tag was `aio` or ended in `-aio`, use `build-N-aio`;
   plain `build-N` from that time has no PostgreSQL in it. The digest always
   works.
3. Read the release or build notes for the target version. Some releases
   rewrite large tables and need extra time and free disk.
4. For a large library, set `SILO_MIGRATE_TIMEOUT=60m` (or `0` for no limit).
   Migrations stop after 20 minutes by default.

## Upgrade (Docker Compose)

1. Find the Compose file the install uses: `grep '^COMPOSE_FILE=' .env`, or
   usually `docker-compose.yml` if unset. Print the image lines of **that**
   file and any override file:

   ```sh
   grep -oE '^ *image: *[^ #]+' <compose-file>
   ```

   Pin the target in `.env` with the variable on the `silo` service's line, as
   a full reference such as `ghcr.io/silo-server/silo-server:build-N`. That is
   `SILO_OMNIBUS_IMAGE` in the current default file and `SILO_IMAGE` in
   `docker-compose.advanced.yml` and older files. Compose ignores the wrong one
   without a warning and uses `latest`. If the line has no variable, pin the
   image in the Compose file itself.

   Keep the install's own Compose file. Replacing an older multi-container
   file with the current default starts Silo on a new, empty database.
2. Update only the Silo service:

   ```sh
   docker compose pull silo
   docker compose up -d --no-deps silo
   ```

3. Watch it start. The user can follow the logs in their own terminal with
   `docker compose logs -f silo`; the agent uses
   `docker compose logs --since 5m silo` and repeats.
4. Wait. When migrations are pending, Silo normally backs up the database
   first, then applies them, all before it opens its HTTP port. Either can
   take many minutes. `docker ps` can show `starting`, then `unhealthy`,
   while a long migration is still running. **Do not restart the container
   during a migration.** That abandons the run and can leave a lock behind.
5. Confirm health:

   ```sh
   curl -fsS http://localhost:8090/api/v1/health
   curl -fsS http://localhost:8090/api/v1/ready
   ```

Unraid: use **Check for Updates** / **Apply Update** on the Silo container (or
set a pinned tag in the template's Repository field), and watch the container
log in the Unraid UI. The same "do not restart during a migration" rule
applies.

## First-run setup appears after an update

If an existing server suddenly shows first-run setup, Silo is probably running
on a new, empty database because its Compose file changed. The old data is
normally still in place. **Do not complete setup or delete anything.**

Anyone who can reach the server can claim it while setup is open. If it is
reachable from the internet, first offer to stop the new `silo` container, or
have the user block access at the proxy or router.

Then confirm where the original PostgreSQL data is, and go back to the Compose
file, storage paths and `SECRET_KEY` used before:

- **Separate PostgreSQL and Redis containers before the update:** the current
  `docker-compose.yml` no longer selects that layout. Set
  `COMPOSE_FILE=docker-compose.advanced.yml` in `.env` and leave out overlay
  files that no longer exist.
- **Single container before the update:** restore the original `/config` mount.

Pin the build that ran before the update; a newer one migrates the old
database as soon as it starts. Apply it with `docker compose up -d`, then check
that the accounts and libraries are back.

## Migration commands

Silo applies pending migrations when it starts, so Docker installs need no
migration command. Never pass `--migrate-only`, `--migrate-down-to` or
`--migrate-status` to `docker compose run silo` or `docker run`. The published
image ignores them and starts a second Silo, which can apply migrations.

On a native install, the user runs these in their own terminal, as the service
account and with the settings file the service uses. Have them check first that
the file is readable and names the right database. Silo continues without a
warning if it cannot load the file, and variables already set in the shell
override it, so a mistake can reach another database.

```sh
silo --env <settings-file> --migrate-only          # apply pending migrations, then exit
silo --env <settings-file> --migrate-down-to <ver> # roll the schema back; can discard data
```

`<ver>` is the last migration to keep. Stop every Silo server before rollback.

Listing applied migrations is covered in `startup-and-database.md`.

## Rollback

- Silo does not promise that an older image can run on a newer schema.
  Rolling back the image alone does not undo migrations.
- The rollback path is: the user restores their pre-upgrade backup with their
  own tools, pins the image variable found above (or the Unraid template's tag) to the build
  noted before the upgrade, then starts Silo. Pin the build **before** starting,
  or Silo applies the newer migrations again. The restore discards every
  change made after the backup.
- The restored database and the `SECRET_KEY` must belong together.
- On a native install, `--migrate-down-to` exists for reversible migrations,
  but some down migrations discard data, and it needs the newer binary to run.
  Read the migration first and treat it as a last resort.
- Never downgrade to a very old build that predates encrypted settings. It
  would misread encrypted values.

## Never do these

- Run `goose fix`, or rename or renumber files in the migrations directory.
- Rename a row in `server_settings`. Encrypted values are bound to their key
  name and become permanently unreadable.
- Change or regenerate `SECRET_KEY` on an existing install. Silo will refuse
  to start, and stored credentials cannot be recovered without the old key.
- Hand-edit the schema, drop tables, or delete rows to "clean up".
- Delete `SILO_DATA_ROOT` or the PostgreSQL data directory to "start fresh"
  unless the user has a backup and explicitly asks for it.
- Change the S3 bucket, endpoint, or path of an existing artwork store in
  settings. Silo refuses to start against a different storage identity; moving
  storage goes through **Admin > Server > Storage**.
