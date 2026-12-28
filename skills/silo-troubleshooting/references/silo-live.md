# Silo Live (Live TV)

Start with the channel type. Ask what the user saw, when (including time
zone), which server and app builds they use, and whether it affects one
channel, one source, one profile, one device or everyone. Use the web app
with the same profile as a comparison when the user has already tried it.

| Channel in the guide | Where it comes from | First check |
|---|---|---|
| Virtual (`scheduled`) | Files from Silo libraries on a schedule | **Admin > Live > Channels**, schedule rule and file access |
| Tuner (`live`) | A network tuner with the HDHomeRun HTTP interface | **Admin > Live > Sources**, device and last lineup refresh |
| Playlist (`live`) | An extended M3U playlist added by an administrator | **Sources**, last refresh and enabled channels |

A separate XMLTV guide can supply program listings for either live source.
A working channel can have an empty guide. A successful import can list a
channel that fails to play.

## Before collecting evidence

- Use existing status, the player's message and **Admin > Logs > Server Log**
  around the failure. Start with component `tv`. Record times, counts,
  states and error codes. Keep names and identifiers local. Never dump
  source, stream or session responses, proxy logs, network traces, M3U
  or XMLTV files.
- Treat source, guide, artwork and stream addresses, request headers and
  signed playback URLs as secrets. The path under `/api/v2/tv/live/s/`
  contains a credential even without a query. The snapshot masks common
  paths. If logs may contain raw upstream data, skip the snapshot and
  have the user read back only the safe fields above.
- Never probe a source or playback URL, even with `HEAD` or `ffprobe`.
  Playback requests can keep a session alive. Use the web admin for setup.
  Discovery, testing a source, refreshing, tuning, stopping streams and
  editing settings are outside read-only diagnosis. Follow the backup and
  consent rules in `SKILL.md` before changes. Have the user do any agreed
  playback reproduction when a free connection is available. A new tune
  can displace viewers, and stopping a shared stream disconnects everyone on it.

## Live is missing or the lineup is empty

1. Check **Admin > Live > Settings** (`/admin/settings/live-tv`). Both
   switches default to off. **Enable Live** (`enabled`) turns on the guide
   and scheduled channels. **Enable live sources** (`live_enabled`) is
   also required for tuners, playlists and automatic source and guide
   refreshes. Admin pages and manual refreshes can work while viewing is
   off. Silo ships without channels.
2. Compare the affected profile's web guide with the app. Check the app
   build for Live support. Jellyfin-compatible clients have no Live TV
   access. If only **On Now** on Home is empty, check row visibility,
   favorites, collection and group filters against the full guide.
3. If needed, interpret the affected profile's existing
   `GET /api/v2/tv/capabilities` result. It requires authentication and
   `X-Profile-Id`. An admin's result cannot establish another profile's
   access. Check the following fields and related errors.

   | Result | What it means |
   |---|---|
   | `state: disabled` or viewer routes return `409 capability_disabled` | Check the main switch. |
   | `not_configured` or `501 capability_unsupported` | Check the installed build and service startup logs. |
   | `available` and `allowed: false` | Check the profile and its visible channels. |
   | `available` and `allowed: true` | Live can appear even with an empty lineup. Tuner and playlist playback also require `live` in `supported_modes`. |

   If both switches are on and only `scheduled` appears, check Live startup
   and ownership errors below. A healthy server can still lack live playback.
4. Check that the source is on and still lists the channel, and that the
   channel itself is on. Newly imported channels default to off. Check
   whether the source enables all new channels or follows selected groups.
   A source group filters the lineup. It grants no access by itself.
5. In **Admin > Users > Users**, open the account's **Profiles** tab. From the
   profile menu choose **Live access > Check access** for that channel.
   In restricted mode a non-admin needs an allowance through the access
   group, account or profile. If the account allows zero standard and zero
   reserved live streams, tuner and playlist channels stay hidden even
   with an allowance. A child always needs a channel collection granted
   directly to that profile.
6. Check channel and program ratings, unrated content and advisory age.
   XMLTV provides no advisory age. A profile requiring one needs a direct
   collection grant for live channels. A grant never overrides rating
   ceilings or library permissions. A hidden channel can return `404` and a
   blocked program can look like an empty slot. Avoid relaxing restrictions
   as a test.

After a restore, recheck switches, access, source configuration and the last
applied refresh. A full restore can retain stricter settings and disable
sources without usable credentials. The operator should re-enter missing
details privately in web admin. Never replace `SECRET_KEY` to recover them.

## A virtual channel is empty or plays the wrong file

Check the rule's libraries, collections, series, filters and schedule against
the current time. Eligible files need a duration. Missing files, extras and
parts of split titles are skipped. Check the same profile's access to the
underlying title and its quality limit. A tune with `no_program` can mean
nothing scheduled, a missing file or a policy restriction.

The server builds schedules in the background. The hourly
`build_tv_schedules` task is hidden. Check logs for rebuild failures. A rule
change preserves the slot already playing. Joining partway through a file
and leaving no resume point are expected. For a file that fails after tune,
use **Admin > Insights > Activity** or **Playback > History** (`origin: tv`) and
[playback and transcoding](playback-and-transcoding.md).

## A tuner, playlist or guide fails to refresh

In **Admin > Live > Sources** (`/admin/live/sources`), open **Channels** or
**Guides**, then the source's **Status**. Compare `last_refresh_at` (attempt)
with `last_success_at` (applied). Check the interval, `next_retry_at` and
the last job result. An interval of zero disables periodic refresh.

| Evidence | Next check |
|---|---|
| Tuner missing from discovery | Check whether broadcasts from Silo's network reach the tuner. Docker networking or a VLAN can separate them. If the device is reachable, the operator can use **Enter tuner address manually** privately in web admin. The device must serve `discover.json`, `lineup.json` and HTTP transport streams. A successful lineup test opens no channel. |
| `never_refreshed` | Check whether the source is enabled, newly configured or awaiting a refresh after an address change. |
| `failed` with `file_not_found` | Check that the playlist or guide is a readable regular file relative to the server's read-only `SILO_TV_IMPORT_DIR` mount. Check permissions as the service user without opening the file. Absolute paths and symlinks outside the mount fail. |
| `unreachable`, `timed_out`, `download_timed_out` or `denied` | Check the server's network or mount availability and retry time. For a denial, have the operator verify upstream authorization privately. |
| `store_failed` | Check server logs and [database health](startup-and-database.md) for errors saving the refresh. |
| `blocked_address` or playback returns `422 tv_source_refused` | Check the address policy below. Retrying the same address cannot fix it. |
| `no_channels`, `unsupported_format` or `too_large` | Check document type, size and rejection counts. Duplicates and unsupported schemes can be skipped. The M3U limits of 200,000 entries and 64 MiB exclude stored video files, which are skipped. The entire document must fit in 1 GiB and each line in 16 KiB. XMLTV limits include 64 MiB compressed and 512 MiB expanded. |
| `held`, even on a successful job | The previous lineup or guide remains. Compare old and proposed counts. Look for a large drop (`shrank`), changed channel identities (`rekeyed`) or stale listings (`expired`). Confirm the intended change with the operator. Never force a refresh or replace an address to bypass a hold. Applying a replacement lineup can lose favorites and mappings. |

Playlist and guide addresses can use HTTP or HTTPS. Private destinations
require the source's `allow_private` permission, which extends to other
private hosts reached through redirects and DNS. Never enable it as a
blanket fix. Tuners stay on their configured device. Loopback, link-local and
metadata addresses are always blocked. So are the server's own addresses,
except (in recent builds) the exact host and port configured for a manual
tuner, or for a playlist or guide URL with `allow_private`. Use the server's
LAN address with an explicit port that Silo, a database, a cache or Meilisearch
does not reserve; `localhost` never works. The checks also apply to nested
requests such as HLS segments and keys.

**Channels play but listings are missing or wrong.** Check the XMLTV
source separately, including current and upcoming coverage and the viewer's
time zone. Inspect the channel's mapping. A manual override takes precedence,
then automatic matching uses the guide ID and name. `off` means intentionally
unmapped. `none` and `shared_guide_id` are unmatched. A suggestion alone
doesn't apply a mapping. Verify listings after the next applied guide refresh.

## A tuner or playlist channel fails to play

Use **Sources > Active streams** and **Admin > Insights > Activity** for
current sessions, **Insights > Live** for past ones. These sessions leave no
library resume point or Continue Watching entry. A tune result of
`session_required` is normal. Check the subsequent live session. A start can
return `starting` and later end with a `refusal`. Record its type and code
or the immediate HTTP problem type and `errors[0].code`, plus `end_reason`.

| Evidence | What to check |
|---|---|
| `409 tv_stream_limit_reached` with `source` | Count distinct channels against the source limit and available tuners. Viewers of one channel share an upstream connection. Other software can occupy tuners. Playlist sources default to one connection. Check combined usage if several share one provider account. |
| `account` | Each viewer counts toward both the account's live allowance and its combined library and live stream limit. |
| `server`, `conversion_off`, `conversion_limit` or `conversion_too_slow` | Separate server capacity, permission to transcode, available conversion slots and encoding speed. Check the actual output in Activity and worker capacity under **Admin > Playback > Nodes**. Respect the rest period and `Retry-After`. |
| `403 permission_denied` | Check Silo playback policy. Distinguish it from a source refresh denial. |
| `422 tv_unsupported_source` | Check stream format and whether this player needs a conversion the server cannot perform. A source verdict can persist for up to a day. |
| `503 dependency_unavailable` | Check source refresh, upstream availability and Live ownership. `repeating_clip` suggests a looping provider response, possibly an expired account or connection limit. Check the rest reason and retry time. Avoid repeated starts. |
| `outranked` or `stopped_by_admin` | A higher-ranked stream claimed a full source's connection or an administrator stopped it. Reserved streams rank above standard streams, then priority decides. |
| `access_changed`, `source_changed` or `upstream_lost` | Check the program boundary and access rules, source edits or upstream reconnects at that time. |

If changing channels lost both streams, check whether the source was full.
When the viewer was alone on the previous channel, Silo can release it
first to free a connection. A failed switch then leaves no stream to resume.

Silo accepts MPEG-TS over HTTP and compatible HLS with transport stream
segments (clear or identity AES-128). DRM, fragmented MP4 input, separate
required audio playlists and AC-4 are unsupported. A compatible player can
receive HEVC directly while another needs H.264 conversion on the same
channel. For missing captions check for CEA-608/708 and player support.
DVB subtitles and teletext are not passed through.

## Stalls, remote failures and rewind

- **Sources > Playback** compares gaps measured at the server with stalls
  reported by players. Older clients may send no stall data. Compare clients
  and LAN versus remote before blaming the source. The viewer's extra buffer
  increases delay on the next start. It does not extend rewind.
- **Remote only.** Check [proxy settings](networking-and-remote-access.md).
  Preserve the full HLS path and query and honor private, no-store responses.
  A master playlist can return `503` during startup. `410 tv_epoch_retired`
  on media tells the player to reload the master. `410 tv_session_ended`
  on the master means the session ended. Never replay signed requests.
- **No rewind.** Child profiles and profiles with maturity limits have
  no timeshift. Check the server window (default 30 minutes, zero disables
  it), the client's requested window and how long the channel has run.
  Check free disk and the scratch budget on the machine running FFmpeg.
  Scratch defaults to `.livetv` under its transcode directory or uses
  `SILO_LIVETV_SCRATCH_DIR`. Disk pressure can shorten the window. Never
  delete scratch files or treat them as recordings.
- **Multiple servers.** One API process owns live playback through a
  PostgreSQL lease. For `live TV owner unavailable`, check database health
  and a direct, reachable `SILO_PEER_URL` per API replica. A single server
  can omit it. Workers need an eligible copy or transcode route with API
  delivery. Losing the owner ends sessions even if library playback works.
- **Recurring failures.** If [metrics](metrics-and-profiling.md) are on,
  `silo_tv_tunes_total` shows tune outcomes. For live channels `on_air`
  means a session may start. It doesn't prove playback started. If Insights
  is incomplete, check `silo_tv_live_history_backlog` and increases in
  `silo_tv_live_history_dropped_total`.

## Scope and escalation

Use the server's [TV API](https://github.com/Silo-Server/silo-server/blob/main/docs/tv-api.md)
and [non-goals](https://github.com/Silo-Server/silo-server/blob/main/docs/non-goals.md)
for the installed build. Exclude DVR, offline live downloads, provider portals
(Xtream or MAC login), `.strm` and equivalent URL shortcuts, plugin sources,
client-side source setup, bundled channels or provider directories,
Silo-hosted guide or logo services, and Live TV over the Jellyfin API.
For a suspected bug in a supported path, follow
[bug reports and feature requests](bug-reports-and-feature-requests.md).
