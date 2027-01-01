# EasyPodcast: architecture and contracts

Version 0.2 (after the specification review). Changes against 0.1: `duration_ms` in EpisodeState;
which time a state carries; the queue is written only by manual edits and hides played and
dismissed episodes; the server check also before resuming a paused episode; no position reports
after an end, dismiss or mark; bulk dismissal by episode state and queue; states of episodes the client
does not have yet are kept; retries also on server errors and in the background; server device
commands and trusted proxy.

This is the contract for the first build. Several agents work in parallel against it, so treat it
as binding: if you need to change it, say so in your report instead of silently diverging. The
product specification (in Czech) is `docs/specifikace.md`; this file turns it into interfaces.

EasyPodcast is a personal podcast system for one listener: a Go server on a small ARM64 home server
and a Flutter client for Android (two e-ink devices) and Linux. Episodes stream straight from the
publisher; the server keeps subscriptions, episode lists and listening state, and the client
keeps a local copy so that it works offline.

## Repository layout and ownership

| Path | Content | Owner |
|---|---|---|
| `server/` | Go module `github.com/jiri-one/easypodcast/server` | WP-S |
| `server/feed/` | shared feed client, parser, episode matching, search, OPML and thumbnails | WP-S |
| `server/applib/` | Go shared library with a C API for the app | WP-S |
| `.github/workflows/server.yml` | server CI and image build | WP-S |
| `app/pubspec.yaml`, `app/lib/main.dart`, `app/lib/app.dart`, `app/lib/core/` | dependencies, entry point, shared models and interfaces | orchestrator |
| `app/hook/` | builds the Go library for each target | WP-P |
| `app/lib/data/`, `app/test/data/` | API client, feed library bindings, local database, repository, sync | WP-D |
| `app/bin/easypodcast_mcp.dart`, `app/lib/mcp/` | Linux stdio MCP server | orchestrator |
| `app/lib/player/`, `app/lib/downloads/`, `app/test/player/`, `app/test/downloads/` | audio, notification, headset, Android Auto, downloads | WP-P |
| `app/android/`, `app/linux/`, `.github/workflows/app.yml` | platform configuration, app CI | WP-P |
| `app/lib/ui/`, `app/lib/l10n/`, `app/l10n.yaml`, `app/test/ui/` | screens, theme, texts | WP-U |
| `wear/` | Wear OS app, a separate Gradle project in Kotlin | WP-W |
| `docs/` | specification, this contract, GUI mockups | orchestrator |

Rules for every agent:

- Edit only the paths you own. If something outside them blocks you, describe the change you
  need in your report.
- Do not run git commands that write (commit, checkout, switch, stash, reset, branch, merge,
  rebase, push). Reading (`git status`, `git diff`, `git log`) is fine. The orchestrator commits.
- `app/pubspec.yaml` already lists the planned packages. Do not edit it; if you need another
  package, finish what you can and name the package and the reason in your report.
- Comments and docstrings explain only a non-obvious why, in the shortest useful sentence. Never
  narrate what the code does.
- No secrets, home IP addresses or real personal data in the repository. Test data uses invented
  podcast names.
- Finish with a report: what you built, how to run and test it, what is missing or uncertain.

## Domain model

Identical in the server, the API and the client.

- **Podcast**: `id` (int), `feed_url`, `title`, `author`, `description` (plain text), `image_url`
  (nullable), `link` (nullable), `subscribed` (bool), `show_in_new_episodes` (bool, defaults to true),
  `episode_count` (int), `played_count`
  (int, episodes with status `played`), `episodes_version` (string, changes whenever the episode
  list of this podcast changes), `last_success_at` (nullable time), `last_error` (nullable string).
- **Episode**: `id` (int), `podcast_id`, `guid`, `title`, `published_at` (nullable time),
  `duration_s` (nullable int, from the feed, often wrong), `enclosure_url`, `enclosure_type`
  (nullable), `enclosure_length` (nullable int), `link` (nullable), `image_url` (nullable),
  `removed_from_feed` (bool). The description is fetched separately.
- **EpisodeState**: `episode_id`, `position_ms` (int ≥ 0), `status` (`""`, `"played"` or
  `"dismissed"`), `duration_ms` (nullable int: the duration measured by the player of the device
  that made the change, so other devices can show the remaining time), `updated_at` (the time the
  change happened, by the clock of the device that made it).
- **Queue**: `episode_ids` (ordered list of int), `updated_at` (time set by a device).
- **WatchEpisodes**: `picked` (ordered list of int: the episodes the listener chose for the watch,
  in the order of choosing) and `downloaded` (list of int: the episodes whose whole file the watch
  has). It is `null` until a signed-in watch has reported what it has.

Times are RFC 3339 strings in UTC with milliseconds, for example `2026-11-26T14:03:07.120Z`.

Derived values, the same everywhere:

- **In progress** (rozposlouchaný): `status == ""` and `position_ms >= 10000`. Sorted by
  `updated_at`, newest first.
- **New state** (`EpisodeState.isNew`): no state, or `status == ""` and `position_ms < 10000`.
  The app labels this state **new** (nový) for episodes published within the New episodes window
  of 30 days, and **unplayed** (nepřehraný) for older or undated episodes. The app and the MCP
  share `newEpisodesCutoff` and `labelledNew` in `core/models.dart`. The cutoff date is inclusive.
- **Played** and **dismissed**: the status says so. Only `played` counts into `played_count`.
- **Queue as shown and played**: the stored `episode_ids` without played and dismissed episodes.
- An episode without a state behaves as `{position_ms: 0, status: ""}` with the oldest possible
  `updated_at`.

## Synchronisation rules

1. In server mode the server owns podcasts and episodes, assigns their IDs and reads the feeds.
   Without a server, the app owns the catalogue and uses the same Go feed code on the device.
   The remaining synchronisation rules describe operation with a server.
2. Every change made on a device produces a complete EpisodeState (or a complete Queue) whose
   `updated_at` is the moment the change happened on that device (listening sample, pause, seek,
   end, dismiss, mark). A pending change keeps its time when it is sent again. A state adopted from
   the server keeps the server's record and time and is never sent back. A new state of an episode
   always gets a later time than the device's previous state of it (add 1 ms on a tie).
3. A processed state or queue replaces a stored one only when its `updated_at` is strictly later.
   The server answers with the stored record either way.
4. The server skips records with `updated_at` more than 24 hours ahead of its clock and processes
   the rest. The 200 reply lists the skipped episode IDs and the literal `"queue"` for a skipped
   queue in `future`. The client keeps those changes pending, repairs their timestamps when it can,
   and retries them.
5. The client sends its pending changes (the latest state per episode, the latest queue) as soon as
   it can: on every pause including automatic ones (headphones unplugged, call, audio focus loss),
   on seek and skip, on completion, on any status or queue change, once when playback crosses the
   In progress threshold, every 30 s while playing, and when the app goes to the background or
   closes. When sending fails (no network, timeout, 5xx) it keeps them and retries with backoff
   (5 s doubling to 5 min) for as long as the process lives, also in the background, and whenever
   the app starts or comes to the foreground. Before a regular pull, the client always sends what
   is pending.
6. The client fetches `GET /api/state` at start, when it comes to the foreground, after a successful
   send that followed an offline period, and every 15 minutes while in the foreground. It applies
   remote records with the same rule as the server (newer `updated_at` wins), except for the
   episode that is playing right now, whose position is never changed from outside.
   With Live changes on (a per-device switch, on by default), the foreground client also keeps one
   waiting request open: `GET /api/state` with `Prefer: wait=50` and the `ETag` of its last reply,
   sent again right after each reply. A reply without `Preference-Applied` (an older server) stops
   it until the next start or return to the foreground; failures back off from 5 s to 5 min, and on
   Android a returning network retries a failed pull and the waiting request at once. A waiting
   reply that only moves positions, without changing the queue, a status, a measured duration, a
   zero position, or In progress membership or order, is saved at once but shown 60 s after the
   last such reply or at the next regular pull, so lists do not redraw every 30 s while another
   device plays.
7. Before playback of an episode starts, and before resuming or seeking an episode that has been
   paused for more than 30 s (from the app, the notification, the lock screen, a headset,
   Bluetooth or Android Auto), the client asks `GET /api/episodes/{id}/state` with a 2 s limit and
   applies a newer remote state first. If the remote state is played or dismissed, an automatic
   start (queue advance) skips the episode, and a start by the listener plays it from 0 as rule 9
   says. Without an answer in time it plays from the local state; its listening is then newer and
   wins, an accepted limitation.
8. Episode lists: the client compares `episodes_version` from `GET /api/podcasts` with its local
   copy and refetches `GET /api/podcasts/{id}/episodes` only for changed podcasts. Up to four lists
   load at once. Each worker waits for pending sends before requesting another list.
   New episodes includes only subscribed podcasts with `show_in_new_episodes` enabled. Like a
   subscription, the preference changes only online, directly on the server. A podcast written
   locally after such a command drops the saved podcast-list `ETag`, so the next pull fetches the
   whole list even if another device has meanwhile restored the old one.
9. Transitions (all produce a new state with the device time):
   - playback reaches the end: `status = "played"`, `position_ms = 0`, and the next queue item
     starts (when the setting is on);
   - dismiss (not offered for played episodes): `status = "dismissed"`, `position_ms = 0`, every
     device deletes its download once it learns of it;
   - bulk dismiss "this and older": the same for each unqueued episode of the podcast published up
     to the chosen one with `EpisodeState.isNew`;
   - mark as played: `status = "played"`, `position_ms = 0`;
   - mark as unplayed: `status = ""`, `position_ms = 0`;
   - starting a played or dismissed episode: `status = ""`, playback from 0.
   After an end, a dismiss or a mark the player sends no further position for that episode until
   it is started again; `Library.recordPosition` ignores episodes that are played or dismissed.
   None of these transitions writes the queue; the queue simply stops showing the episode.
10. "The end" means the player reports the completion of the stream. A pause, seek or periodic
    report near the end only records the position, so the outro is never cut; the listener can
    mark the episode played by hand. A sleep timer set to the end of the episode stops there,
    before the next queue item starts.
11. The queue is written only by manual edits (add, remove, move). Before such an edit the client
    refreshes the queue from the server when it can (2 s limit), so it edits the current list.
    The Linux app waits for such an edit before it closes.
    Played and dismissed episodes drop out of the stored list at the next manual edit. Enqueueing
    a played or dismissed episode first clears its status and position.
12. A state or a queue entry for an episode the client does not have yet is kept, never dropped;
    the client refreshes the podcasts and the changed episode lists to get the episode.
13. Episodes are picked for the watch only online, directly on the server, like a subscription. A
    pick ends when its episode becomes played or dismissed. Picking a played or dismissed episode
    clears its status and position, here on the server, so a picked episode is never finished.
    Clients show a change of `watch` at once, unlike a moved position.

## HTTP API v1

Base URL `https://easypodcast.jiri.one/api` in production, `http://localhost:8080/api` locally.
JSON in UTF-8. Every endpoint except `POST /api/login` and `GET /health` needs
`Authorization: Bearer <token>`. Requests without a valid token get 401. Errors include
`{"error": "<message>"}` with status 400, 401, 404, 409, 413, 422, 429, 500, 502 or 504.

| Method and path | Request | Response |
|---|---|---|
| `POST /api/login` | `{"username", "password", "device_name"}` | 200 `{"token", "device_id", "server_id"}`, 401 for wrong credentials, 429 when the per-address or global login limit is reached |
| `POST /api/logout` | – | 204, revokes the token used |
| `POST /api/devices` | `{"device_name"}` | 201 `{"token", "device_id", "server_id"}`: a new device of the same user with its own token, for a device where nobody can type the password. 400 for an invalid name, as on login |
| `GET /api/podcasts` | – | 200 `[Podcast]`: every podcast that is subscribed, has an episode with a state, or has an episode in the queue or picked for the watch; supports `ETag`/`If-None-Match` |
| `GET /api/podcasts/preview` | `feed_url` | 200 `{"description", "link", "episode_count", "episodes": [{"title", "published_at", "duration_s"}]}` with at most five episodes, newest first. `link`, `published_at` and `duration_s` are nullable. An empty feed has `"episodes": []`. 422 for an invalid address or unusable feed. |
| `POST /api/podcasts` | `{"feed_url"}` | 201 Podcast after a synchronous fetch (max 80 s overall), 200 if it existed (it is subscribed again), 422 if the URL is not a usable feed |
| `POST /api/podcasts/import` | `{"feed_url", "aliases": [URL], "title", "author", "description", "image_url", "link", "subscribed", "show_in_new_episodes", "ambiguous_guids": [hash], "episodes": [Episode]}` | 200 `{"episode_ids": [server IDs]}` in request order, including repeats. 400 for invalid input, 413 over 1 MiB, 422 above 50,000 stored episodes or ambiguous GUIDs per podcast. |
| `DELETE /api/podcasts/{id}` | – | 204, unsubscribes and keeps everything |
| `PUT /api/podcasts/{id}/feed` | `{"feed_url"}` | 200 Podcast after fetching the new feed (max 80 s overall). Episodes are matched as in a refresh, so episodes, listening states and the queue stay. Earlier addresses stay aliases. Errors leave the podcast, episodes and aliases as they were. 400 for an invalid ID or body, 404 for a missing or unsubscribed podcast, 422 for an unusable feed, an address belonging to another podcast (including after permanent redirects), or a feed sharing no episode with a podcast that has stored episodes. |
| `POST /api/podcasts/{id}/refresh` | – | 204 when the attempt to fetch this subscribed podcast ends, including feed failures (see `last_error`). 400 for an invalid ID, 404 if missing or unsubscribed, 504 `feed refresh timed out` after 80 s. |
| `PUT` or `DELETE /api/podcasts/{id}/new-episodes` | – | 204; PUT shows the podcast in New episodes, DELETE hides it (`show_in_new_episodes`). 404 for an unknown podcast |
| `GET /api/podcasts/{id}/episodes` | – | 200 `[Episode]`, newest first; `ETag` |
| `GET /api/podcasts/{id}/search` | `q` (at least two characters after trimming whitespace), optional `played=true` or `played=false` | 200 `{"episode_ids": [episode IDs]}` in episode list order, up to 200. Every whitespace-separated term must occur in the title or plain-text description, ignoring case and diacritics. `true` selects stored status `played`, `false` selects all other episodes, including those without state. Omit `played` to search all states. The filter applies before the limit. 400 for a missing or short query or an invalid `played` value, 404 for a missing podcast. |
| `GET /api/search` | `q` (at least two characters after trimming whitespace), optional `played=true` or `played=false` | 200 `{"episode_ids": [episode IDs]}` for subscribed podcasts, up to 100. Uses the same matching and filtering rules before the limit, excluding episodes with every term in the title because the app matches titles itself. Sorts by publication date, newest first, with undated episodes last and higher IDs first when dates tie. 400 for a missing or short query or an invalid `played` value. |
| `GET /api/directory` | `q` (at least two characters after trimming whitespace) | 200 `[{"feed_url", "title", "author", "image_url", "subscribed"}]`: at most 25 podcasts in Apple's order, after Youradio Talk's matches when no Apple result matches; `image_url` is nullable; `subscribed` is true when `feed_url` is a known address of a subscribed podcast. 404 when directory search is off, 400 for a missing or short query, 502 when Apple fails, times out or answers with something unusable; a failed Youradio request still answers 200 with Apple's list. A result is subscribed with `POST /api/podcasts`. |
| `GET /api/episodes/{id}` | – | 200 Episode plus `"podcast_title"` and `"description"` (plain text, links written as URLs) |
| `GET /api/episodes/{id}/thumbnail` | `image`: the episode's image address as the app knows it | 200 `image/jpeg`: the middle square of the episode's own image, at most 128 × 128 px (limits in `server/README.md`). 404 for an unknown episode or when its image address is missing or differs from `image`, 502 when the image cannot be fetched or read |
| `GET /api/state` | Optional `If-None-Match`; optional `Prefer: wait=N` (whole seconds, at most 60) | 200 `{"episodes": [EpisodeState], "queue": Queue or null, "watch": WatchEpisodes or null, "server_time", "server_id"}` with `ETag`, or 304 with an empty body when the validator matches. With a wait and a matching validator, the reply comes when a state change commits (200) or after N seconds (304). Every 200 and 304 reply to a valid wait carries `Preference-Applied: wait=N`. |
| `POST /api/state` | `{"server_id": "<stored UUID>", "episodes": [EpisodeState], "queue": Queue}`, all fields optional | 200 `{"episodes": [EpisodeState as stored], "queue": Queue or null, "unknown": [episode IDs], "future": [episode IDs or "queue"], "server_id": "<current UUID>"}`. 409 `{"error": "server identity changed", "server_id": "<current UUID>"}` when the supplied UUID differs. |
| `GET /api/episodes/{id}/state` | – | 200 `{"state": EpisodeState or null}` |
| `PUT` or `DELETE /api/episodes/{id}/watch` | – | 204; PUT picks the episode for the watch and clears a played or dismissed state, DELETE ends the pick. Picking it again keeps its place. 404 for an unknown episode |
| `PUT /api/watch` | `{"downloaded": [episode IDs]}` | 204; a watch reports all episodes whose whole file it has. 400 without the list |
| `POST /api/refresh` | – | 202 `{"running", "done", "total"}`, queues or joins a manual pass over all subscribed feeds |
| `GET /api/refresh` | – | 200 `{"running", "done", "total"}`, current manual refresh status |
| `GET /api/opml` | – | 200 OPML of subscribed podcasts |
| `POST /api/opml` | OPML document as the body | 200 `{"added", "existing", "failed": [{"feed_url", "error"}]}` |
| `GET /health` | – | 200 `{"status": "ok"}` if the database is reachable and its recorded migrations match this binary, otherwise 503 |

On `POST /api/podcasts/import`, each episode includes `description`, nullable `estimated_publication`
and zero-based `feed_order` (null for archived episodes). Enclosures require HTTP(S). Invalid links
and images become null. IDs and extra fields are ignored. Split long lists only at episode
boundaries, repeating all other fields including the SHA-256 hashes of
ambiguous GUIDs (64 hex digits each). The server uses the first known address, trying `feed_url`
before the aliases, and keeps any unclaimed addresses. It preserves existing podcast details,
the New episodes setting and all matched episodes. Only `subscribed: true` restores a subscription.
If several episodes match by enclosure URL, those in the last fetched feed come first, then lower
IDs. Use the returned IDs for listening states and the queue on `POST /api/state`.

On `POST /api/state`, an omitted or null `server_id` is accepted for older clients. A mismatch
aborts the transaction before any episode or queue writes. On 200, `episodes` echoes the stored
states for known episode records the server processed. `queue` always returns the stored queue
or `null`, including after a skipped queue update. `unknown` lists missing IDs from processed
episode states and queue entries. The client drops those pending episode changes unless the ID
also appears in `future`. Both lists are empty arrays when there are no entries. A body over 1 MiB
gets 413.

## Server (WP-S)

- Go 1.27 (the toolchain on the build PC is 1.27.4), standard `net/http` routing, `pgx` v5
  (`pgxpool`), `github.com/mmcdole/gofeed`, `golang.org/x/crypto/argon2` for passwords,
  `golang.org/x/net/html` to turn descriptions into plain text, `golang.org/x/image` to read
  WebP and scale episode thumbnails. Few other dependencies.
- Configuration from the environment: `EASYPODCAST_DATABASE_URL` (required),
  `EASYPODCAST_LISTEN` (default `:8080`), `EASYPODCAST_REFRESH_INTERVAL` (default `1h`),
  `EASYPODCAST_USER_AGENT` (default `EasyPodcast/<version> (+https://github.com/jiri-one/easypodcast)`),
  `EASYPODCAST_DIRECTORY_URL` (default `https://itunes.apple.com/search`; `off` turns directory search off; production adds `?country=CZ`),
  `EASYPODCAST_YOURADIO_URL` (default `https://api.youradio.cz/news/v2.0/shows`; `off` turns the Youradio fallback off).
- Commands of the single binary `easypodcast`: `serve` (runs migrations first), `migrate`,
  `user set-password <name>` (asks twice without echo, creates the user if missing; nothing is
  generated), `devices list`, `devices revoke <id>`, `devices revoke --all`, `new-server-id`,
  `import-opml <file>`.
- Behind the reverse proxy every request comes from the proxy: the login limit uses the client
  address from `X-Forwarded-For` only when the direct peer is in `EASYPODCAST_TRUSTED_PROXIES`
  (comma-separated addresses or CIDRs, empty by default). It skips trusted addresses from the
  right and uses the first address outside the trusted set.
- PostgreSQL in a shared server: the role owns only its own database. Migrations must not need a
  superuser, extensions, `CREATE DATABASE` or the `postgres` database. Embedded SQL migrations
  with a `schema_migrations` table. A recorded migration unknown to the binary prevents startup.
- Server identity is a database UUID. After restoring a backup, run `new-server-id` before
  starting the server. Clients keep the UUID with their local copy, compare it on login and in
  state replies, and send it on each `POST /api/state`. The server checks the supplied UUID inside
  the state transaction. A 409 or a changed UUID tells the client to discard its local copy and
  pending changes and fetch all podcasts, episodes and state again. A 304 on `GET /api/state`
  confirms the UUID and state covered by the saved validator. The state validator changes when
  the UUID, an episode state, the queue, or `watch` changes, and when a device is removed.
  `GET /api/state` provides `server_time` on 200.
- `watch.downloaded` is the report of the device added last among those that have reported.
  Removing a device removes its report. Picks stay, so a new watch takes them over.
- A waiting state request holds no database connection. An API request that commits a change
  wakes it; changes made by CLI commands show when the wait ends. A client going away and server
  shutdown end the wait.
- Single user: a `users` table exists only for the login; devices have their own tokens (32 random
  bytes, stored as SHA-256), revocable individually or together. A signed-in device can add another
  one, which keeps its access when the first is revoked. After a loss, check `devices list` for
  devices nobody knows.
- `server/feed` handles feed requests, parsing, previews, directory search, text normalization,
  OPML and thumbnails. Both the server and the app export subscriptions without a title as OPML
  outlines with `xmlUrl` and no `text` attribute.
  The pure function `MatchEpisodes` takes stored identities in live then archived order, known
  ambiguous GUID hashes and the incoming items. The server stores its decisions and new hashes in
  the feed transaction, archives missing episodes and updates feed order and version. Scheduling,
  configuration, logging and the HTTP API stay in the server.
- Feeds: each subscribed podcast is fetched every refresh interval with jitter and
  `ETag`/`Last-Modified`. Up to eight requests run at once. Three may read and parse bodies at
  once. A background refresh leaves one request and one parser available for a preview,
  subscription, feed change or single-podcast refresh. Fetching and parsing share a 60-second budget.
  Waiting for a parser counts only towards the caller's deadline.
  The decompressed size cap is 64 MiB, and only one
  response over 8 MiB is processed at a time. On errors the interval doubles up to 24 h. A permanent
  redirect updates `feed_url`. Items without an enclosure are skipped. Episodes are matched by
  GUID, without GUID by enclosure URL; changed fields are updated; episodes gone from the feed are
  marked `removed_from_feed`, never deleted. `episodes_version` changes with every change of the
  list. Feed order is stored per podcast to preserve the order of items with tied or missing dates.
  Import works without fetching the feed and schedules a full refresh as soon as it adds episodes.
  A request to refresh all podcasts joins any queued or running manual pass. Its status lives in
  memory. The total is zero until the feeds are listed, and done counts finished attempts including
  failures and skips. Both counts are zero when idle. A request to refresh one podcast runs the
  fetch attempt of a scheduled pass for that feed at once, due or not, and answers when it ends.
  Previews, subscriptions, feed changes and single-podcast refreshes have an overall 80-second limit.
  Only the manual pass over all feeds reports progress.
- Directory search makes at most two directory requests through the feed HTTP client (public
  addresses only unless `EASYPODCAST_ALLOW_PRIVATE_FEEDS`, the server User-Agent, no feed slot,
  redirects followed). They share an 8-second deadline and each has a 1 MiB body limit. Apple uses `term`, `media=podcast`,
  `entity=podcast` and `limit=25`, keeping other configured parameters such as `country`.
  Results need a usable HTTP(S) feed URL and a title. Apple results keep their order and the
  first result for each normalized feed URL. After a successful Apple search with no match,
  Youradio Talk uses `search` and `limit=25`, keeping its other configured parameters. A match
  contains every whitespace-separated query word as a substring of the title or author, ignoring
  case and diacritics. Matching Youradio results go first in their own order. A Youradio result
  is dropped when its normalized feed URL repeats an Apple or earlier Youradio feed, or its title
  matches an Apple title after folding case and diacritics and collapsing whitespace. The answer
  has at most 25 results. The server never caches searches or logs the search text.
  Opening an unsubscribed result fetches its feed on the server or, without a server, on the
  device. Estimated dates only affect which episodes are newest. Neither side caches the
  preview or logs the address.
- Description: HTML turned into plain text, a link written as `text (url)` when the text differs
  from the URL, at most 20 000 characters.
- Logs: plain text via `log/slog`. HTTP 500 logs include the method, route pattern, status and
  SQLSTATE when available.
- Container: multi-stage `server/Dockerfile`, static binary, non-root, CA certificates included,
  `linux/arm64` and `linux/amd64`. Image `ghcr.io/jiri-one/easypodcast`.
- CI `.github/workflows/server.yml` runs `go vet` and tests against PostgreSQL 18. It publishes a
  multi-arch image per qualifying ref, tagged `main` on the main branch or with the `v*` tag.
  The commit SHA identifies the binary version and image revision.
- Tests: the state rules (newer wins, equal or older ignored, identity conflicts, 24 h skips,
  unknown IDs), every endpoint with `httptest`, feed parsing fixtures (missing GUIDs, changed
  enclosure URLs, odd dates, HTML descriptions), and migrations on a real PostgreSQL when
  `EASYPODCAST_TEST_DATABASE_URL` is set (otherwise those tests skip).

## Client (Flutter)

- Flutter 3.50, Dart 3.14, `material_ui` (Material as a package, like the listener's other apps),
  Android and Linux. Android package `one.jiri.easypodcast`.
- Packages already in `pubspec.yaml`: `just_audio`, `audio_service`, `just_audio_media_kit` and
  `media_kit_libs_linux` (Linux audio), `sqflite_common_ffi` (Android and Linux), `path`,
  `path_provider`, `http`, `shared_preferences`, `background_downloader`, `url_launcher`, `intl`,
  `flutter_localizations`.
- State management as in the listener's apps: plain `ChangeNotifier` and `ValueNotifier`, no
  framework. One `AppServices` object built in `main.dart` holds the services.
- `app/lib/core/` holds the shared models and the interfaces below; the implementations live in
  the owners' folders. The UI depends only on `core/`.
- Texts in Czech and English via `flutter gen-l10n` (`app/lib/l10n/app_cs.arb`, `app_en.arb`).

### Running without a server

The first screen offers a device-only library or a server sign-in. A known server address opens
sign-in directly, with Back to the choice. `DefaultSyncService.api` selects `LocalApiClient` when
`meta.local_mode` is `1`, otherwise `HttpApiClient`. Both `AppServices` and `SqfliteLibrary` use the
active client. Switching to device-only mode keeps the copy and gives it a new random UUID in
`meta.server_id`. Each catalogue write checks that UUID in its transaction so a late reply cannot
change another library.

The app uses the bundled SQLite in a worker isolate on both platforms. Android enables
write-ahead logging with full synchronization. Linux keeps the default rollback journal so a
read-only MCP session can open a closed database without creating files. The worker outlives a
Flutter engine that Android destroys, so it then closes the file and rolls back an open
transaction. The app refuses a file from a newer version.

SQLite schema 6 adds `local_podcasts` (including validators, refresh schedule, feed order and
episode-list version), `local_feed_aliases`, `local_episodes` (including descriptions and normalized
search text) and `local_ambiguous_guids`. Newly allocated podcast and episode IDs start above 2^40.
The library keeps its usual copy of the lists. Schema 6 also stores GUIDs in `episodes` and drops
old list versions and ETags once so the next server pull fills them. Startup skips the GUID column.
Lists sort by ascending position relative to the end, so prepending a new episode leaves older
rows untouched. Existing positions stay valid until the list next changes.
The only listening state and queue are in `episode_states` and `queue`. A push acknowledges the
records sent, a state pull reports no change, and an episode state lookup returns null. Live waiting
is disabled and a wait request raises `StateWaitUnsupported`.

The app checks for due feeds on startup, return to the foreground, a usable Android network and
every 15 minutes while in the foreground or playing. It skips automatic passes without an Android
network. There is no background job. A pass runs up to seven feed requests at once, leaving an
eighth slot for the listener. The library pulls once at the end of a changed pass. A manual pass
reports progress separately and single-feed refreshes can run at once. Concurrent requests for one
podcast share an attempt. On exit the app cancels native requests, starts no more and waits up to
a second for the interrupted feeds to be saved as due.

The device saves a SHA-256 digest of the final response URL and decompressed feed body in
`local_podcasts`. A matching digest skips parsing and episode matching while updating the HTTP
validators and refresh schedule. A release that parses feeds differently must clear the digests and
validators, otherwise unchanged feeds keep their old content.

Each attempt commits the next failure count and backoff before making the request. Success schedules
another fetch in one hour with ±10% jitter. Failures double the delay with up to 10% subtracted,
capped at 24 hours. Connection errors restore the previous count and retry in a minute. A next
refresh more than 24 hours ahead counts as due after a clock change. A successful response updates
the catalogue in one transaction using bounded batches. Each episode carries the first eight bytes
of SHA-256 over its stored fields except the GUID as 16 hex digits. The hash input uses length-prefixed
strings and distinguishes null from empty text or zero. Matching this fingerprint, resolved
GUID, estimated publication and archive status avoids rewriting an unchanged row.

The device supplies its country to Apple when available and uses Youradio only for Czech language
or country. The app generates thumbnails from publisher images and respects the Android Wi-Fi-only
download setting. OPML import runs seven subscriptions at a time without a deadline for the whole file.
Local catalogue searches use the first 900 distinct normalized words to stay within SQLite's
parameter limit. Global searches exclude title-only matches before taking the newest 100.

#### Disconnecting

The Server page and the initial choice after sign-out both convert the saved copy. An active
session first tries to send pending changes and pull once, with a combined ten-second deadline.
The app invalidates outstanding requests and revokes the token on a best-effort basis. It computes
search terms and, for lists with undated episodes, estimated dates before converting every podcast
and episode in one transaction. Saved lists start at local version 0 without a server ETag, so the
first pull reuses them until a feed changes. IDs, playback, downloads, the queue and pending
changes survive. Queue edits and bulk dismissals waiting for the server still apply to the saved
episodes. Listening records and queue entries without a known episode are dropped.

The saved list keeps undated items in place until the first refresh. Feeds start due, without
validators or failures. Missing GUIDs fall back to enclosure matching and, for an address the feed
has changed, to the title and publication time in the first refresh. The device only discovers
ambiguous GUIDs that repeat in a feed it sees. The first refresh fills in uncached descriptions
for episodes still in the feed. An uncached archived description stays empty.

#### Connecting a device library

Sign-in from the Server page defaults to moving the library. Turning that off requires confirmation
and replaces the library with the server copy. In both cases the local client remains active and
the new token stays in memory until the app has fetched the server's podcasts and episode lists.

The app starts no automatic refresh during a move or restore, including backup validation and
confirmation. If the device library is active afterwards, the app checks for due feeds at once,
even on failure or cancellation. Both stop playback before the replacement and once more after it,
before the new library accepts changes: playback started in between still uses an old episode ID.

During a move the app imports each locally listed podcast in requests under 900 KiB, current
episodes before archived ones and each group in ascending ID order. It keeps the returned ID
mapping and rechecks for additions or changes before fetching the server copy. It reads up to
four episode lists at a time and waits for active requests to end on cancellation. An unsubscribed
show may stay hidden on the server until its first state push. The app gets its list via an
imported episode and keeps its local title and other details until that pull.

The app verifies the mapping and catalogue again inside the replacement transaction. It allows
up to three passes if the catalogue changed or an ID is missing. The transaction installs the
server session and complete copy, clears the local catalogue and sync validators, and marks
remapped states and queue pending. For collisions the newest state wins and the first queue entry
stays. Completed downloads and automatic download exclusions move before listeners see the copy.
Unfinished downloads are discarded. Ordinary sync then sends the changes and pulls. Cancellation
or failure before replacement leaves the device library in place. The app tries to revoke the new
token and subsequent imports can safely repeat.

#### Device backups

Settings offers backup only without a server. `file_picker` saves or opens a gzip file named
`EasyPodcast-YYYY-MM-DD.json.gz`. The uncompressed content is UTF-8 JSON Lines with an 8 MiB
limit per line.

1. The header has `format: "easypodcast-library"`, `version: 1`, UTC `created_at` and the podcast
   count in `podcasts`.
2. Each `{"podcast": ...}` line holds one import document with an additional local `id` on each
   episode. The backup includes hidden unsubscribed podcasts.
3. `{"states": [EpisodeState]}` lines hold up to 2,000 states each.
4. The mandatory last line holds `{"queue": Queue or null}`. Anything after it is ignored: on
   Android the end of an older, longer file stays behind a backup that overwrote it.

Workers process the file line by line. Only the compressed file needs to be held as bytes for
the picker. A new backup is read back and checked before it is offered for saving. Restore refuses
files over 256 MiB or with over a million episodes and addresses. It validates the whole file
before confirming replacement and stopping playback. It reads the file again to create a fresh
catalogue, search texts, queue, states and list copy in one transaction. It assigns new IDs and
a new library UUID and makes feeds due immediately. Backups contain private feed addresses. Audio
files are excluded and restore removes downloads.

### Native feed library

The build hook compiles `server/applib` with Go 1.27 and cgo for the target ABI and bundles
`libeasypodcast.so`. The library and Go runtime load on the first native call through
`FeedLibrary` in `app/lib/data/feed_library.dart`.

The methods are `normalize_url`, `fetch`, `preview`, `match`, `normalize_texts`, `search_directory`,
`parse_opml`, `export_opml` and `thumbnail`. Each runs in `Isolate.run`, including UTF-8 JSON
encoding, the blocking `easypodcast_call(method, request)`, decoding, `easypodcast_free(reply)`
and construction of the typed result. A reply contains a result or a connection, feed or internal
error. The library reports invalid UTF-8 or JSON, unknown methods, malformed GUID hashes and
recovered panics as internal errors. The local C API uses Unix milliseconds.
`easypodcast_cancel()` runs directly and cancels all current calls. The device uses its environment
proxy, allows private addresses and disables HTTP keep-alives. Go collects garbage more often above
256 MiB, and the library returns its memory to the system when the last running call ends. The
linker flag for that on Android names a variable of the Go runtime and does nothing if a new Go
renames it, so check the app's memory after a Go upgrade.

App CI installs Go from `server/go.mod` for tests and builds. It runs on changes to the app, both
Go packages and the module files, and checks for the library in the Linux bundle and all three
Android ABIs.

### Local MCP server

- The Dart stdio entry point builds with `dart build cli -t bin/easypodcast_mcp.dart`. It reuses
  the Flutter-free `core/api.dart`, `core/models.dart`, `data/http_api_client.dart`, and
  `ui/podcast_search.dart`.
- Before each call it reads the Linux app's mode and saved sign-in from `meta` through a
  short-lived, read-only SQLite connection. A 401 or changed sign-in clears the cached session.
  Without a server the tools return `account` with “EasyPodcast on this computer runs without a
  server. These tools need one.” They never access the local catalogue, listening state or queue.
- It computes In progress, Queue, New episodes, and title matches from API v1. Its in-memory
  cache uses ETags and episode-list versions, and clears on a server identity change.
- It sends all library edits through the existing HTTP API. The private SQLite journal records
  the before and verified after values for each edit, including feed address changes but not
  feed refreshes, scoped to the server URL and ID. Undo
  checks the after values and sends the previous ones as a new write. The existing Go server
  provides the same API to the app and the MCP.

### Interfaces in `app/lib/core/`

- `models.dart`: `Podcast`, `Episode`, `PodcastPreview`, `EpisodeState`, `QueueState`,
  `EpisodeStatus`, with `fromJson`/`toJson` matching the API. `Episode.guid` defaults to an
  empty string.
- `api.dart`: `ApiClient` defines the operations shared by `HttpApiClient` and `LocalApiClient`.
  Both throw `ApiException` (with the HTTP status) or `OfflineException`. Only `HttpApiClient`
  has `login`, `logout`, `changeFeed` and `importPodcast(bytes)`. The last returns the ordered
  server episode IDs.
- `library.dart`: `Library extends ChangeNotifier`, the local view of everything: podcasts, episodes
  of a podcast, in progress, queue, new episodes, downloaded episodes, and the commands
  (subscribe, unsubscribe, play bookkeeping, dismiss, mark played, mark unplayed, enqueue,
  dequeue, move in queue). Commands change the local database at once and schedule a send.
  `watch` and `setPickedForWatch(episodeId, picked)` cover rule 13.
- `sync.dart`: `SyncService` exposes the active `api`, `isLocal`, `useWithoutServer()`, start, stop,
  `syncNow()`, `freshStateBeforePlay(episodeId)` and `ValueListenable<SyncStatus>` for the UI.
  `isLoggedIn` means a library is active in either mode. The optional `LibraryTransfer` on
  `login` carries the move choice, progress callback and cancellation. `saveBackup()` returns
  compressed bytes and `restoreBackup(bytes, confirm)` asks for confirmation with the date and count.
  The app supplies `stopPlayer` and `downloads` for library replacement.
- `player.dart`: `PlayerController extends ChangeNotifier` (current episode, playing, position,
  duration, speed, sleep timer; `play(episodeId)`, `pause()`, `seekBy`, `seekTo`, `setSpeed`,
  `setSleepTimer`).
- `downloads.dart`: `DownloadService extends ChangeNotifier` (`download`, `delete`,
  `statusOf(episodeId)`, `localFileOf(episodeId)`). `replaceLibrary(ids, replace)` serializes the
  switch and ID changes with download commands.
- `settings.dart`: `Settings` (server URL, device name, skip back/forward seconds, speed, keep
  screen updates sparse on e-ink) persisted in `shared_preferences`.

### Wiring

`main.dart` (orchestrator) builds the app from factories that the owners provide with exactly these
names and signatures:

```dart
final (settings, data) = await openDataLayer();             // lib/data/data_layer.dart (WP-D)
final downloads = await openDownloads(                      // lib/downloads/downloads.dart (WP-P)
    library: data.library, settings: settings);
final player = await openPlayer(                            // lib/player/player.dart (WP-P)
    library: data.library, sync: data.sync, downloads: downloads, settings: settings);
data.sync
  ..stopPlayer = player.stop
  ..downloads = downloads;
await data.sync.start();
runApp(EasyPodcastApp(services: AppServices(               // lib/ui/app_root.dart (WP-U)
    settings: settings, library: data.library, sync: data.sync,
    player: player, downloads: downloads)));
```

- WP-D: `typedef DataLayer = ({Library library, SyncService sync});`
  and `Future<(Settings, DataLayer)> openDataLayer()`. Settings and the library load concurrently
  before the first frame. The local database also holds the device token, so on Linux
  `openDataLayer` tries to remove group and other access to its folder
  (`chmod 700`) and starts anyway when that fails.
- WP-P: `Future<DownloadService> openDownloads({required Library library, required Settings settings})`
  and `Future<PlayerController> openPlayer({required Library library, required SyncService sync,
  required DownloadService downloads, required Settings settings})`. The player plays the local file
  when `downloads.localFileOf(id)` is set, otherwise the enclosure URL; it calls
  `sync.freshStateBeforePlay`, then `library.prepareForPlayback`, reports through
  `library.recordPosition` and `library.markCompleted`, and tells `sync.setPlayingEpisode`. While
  a seek is in flight and no other command waits behind it, skips add to its target and an
  absolute seek replaces it; otherwise they queue in order. The player shows each target as it
  changes and records the last one once the engine settles on it. The download
  service listens to `library.finishedEpisodes` and deletes those files when
  `settings.deleteAfterPlayed` is on (dismissed episodes always). It drops a download whose
  enclosure URL changed, except a finished one whose URL differs only in the query or fragment,
  such as a new access token.
- WP-U: `EasyPodcastApp` plus `lib/ui/demo/demo_main.dart`, an entry point with fake services and
  invented content, so the UI runs without a server: `flutter run -d linux -t lib/ui/demo/demo_main.dart`.

## Watch app (Wear OS)

A small player for listening to headphones without the phone. It is one more client of the server,
with its own token. The phone only signs it in. It needs a server and plays only downloaded files.
Kotlin, Compose for Wear OS and Media3, in its own Gradle project `wear/`. Google's Data Layer
connects it to the phone app only when both have the same application ID and signing key.

### Signing in from the phone

1. The watch app declares the capability `easypodcast_watch`. When the phone knows a watch with it,
   the Server page offers to sign the watch in.
2. The phone looks for the watch within reach, asks the server for a token with `POST /api/devices`
   under the name of the watch, and sends the watch a Data Layer request `/session` with
   `{"server_url", "token", "server_id"}` in UTF-8 JSON. A request is delivered once and, unlike a
   data item, never stored.
3. The watch saves the session and replies `ok`. Without that reply in 15 s the phone revokes the new
   token.

Signing in again replaces the session and revokes the old token. A different `server_id` also clears
what the watch keeps. After a 401 the watch asks to be signed in again and keeps its episodes and
unsent positions.

A token is revoked with a single request. When that fails, `devices list` still shows the unused
device, and it can be revoked there.

### Picking episodes elsewhere

The listener picks an episode in the app on the phone or the computer and does nothing on the watch.

1. The app offers picking only while `watch` is not null: with a signed-in watch whose app knows
   picks, and never without a server.
2. The watch learns of picks from `GET /api/state` and downloads them itself. When the phone app
   learns that they changed, it also sends the watch the Data Layer message `/refresh`, without data
   and without checking the delivery, so that a watch nearby starts at once.
3. The watch reports its complete files together with its unsent states: before its first pull after
   signing in, even when it has none, and whenever they have changed since the last report.

### What the watch keeps

- **Wanted episodes**: all picked ones and the three the watch would keep without them, the newest one
  in progress and then the queue as shown. They come from `GET /api/state` and their details from
  `GET /api/episodes/{id}`. The watch never fetches lists of podcasts or episodes.
- It saves only these episodes, others whose file it still has, and unsent changes, all with their
  states. The queue is read-only.
- The list shows unfinished episodes with a complete file, at most three besides the picked ones. The
  first one is what the tile and the headphones play:
  1. the episode played last on the watch, if it is in progress and no episode has been picked since;
  2. picked ones: those in progress, newest first, then the others in the order of choosing;
  3. others in progress, newest first;
  4. the rest in queue order.

### Downloads

- On the charger a job runs every 15 minutes, and Android can start it some 10 minutes late. It
  synchronises and, when a wanted episode is missing, asks the system for Wi-Fi, because near the phone
  the watch uses its slow Bluetooth connection. It downloads one episode at a time.
- Off the charger another such job downloads only picked episodes and the rest of a file it began on
  the charger. It needs a battery that is not low and an unmetered network. Near the phone that means
  the phone is on Wi-Fi, so the watch does not look for Wi-Fi where there is none.
- The message `/refresh`, signing in and opening the app synchronise at once over any network and
  start a run, which off the charger waits for an unmetered network too. Runs never overlap, and a
  pick that comes during one is downloaded right after it. A failed run is repeated once, after 30 s.
- An interrupted file continues with `Range` and `If-Range`. A file that does not play is deleted and
  downloaded again. At least 256 MB stay free.
- A finished episode loses its file at once. An unfinished one that is no longer wanted keeps it
  until all wanted episodes are there, so there is always something to play.
- The list says what missing episodes wait for: the charger, Wi-Fi, free space or another attempt.
- Android runs no jobs for an app that was never opened, not even on the charger. After the sign-in
  the phone therefore asks to open the watch app once.
- Off the charger Android holds jobs back from two minutes after the display goes off until it lights
  up again.
- With an exemption from battery optimisation (`README.md`) jobs run without the app ever being
  opened, and while the display is off at least every 28 minutes.

### Playback and positions

- Synchronisation rules 2 to 7 and 9 to 12 apply, with these differences:
  - A failed send waits for a system job that runs once a network is available, also when the app
    is closed. Rule 5's retries while playing come from the next report.
  - The watch fetches the state only when its app opens, after signing in, on the message `/refresh`
    and in the download jobs. A newer position then also moves a paused episode in the player.
  - A finished episode is never started again: the watch moves on to the next one it has. After the
    end comes the next picked episode in the order of the list, then queued ones, always only those
    that are on the watch.
- The downloaded file is complete, so its end is the end of the episode.
- Sound goes only to headphones or a speaker connected to the watch. Without them playback waits and
  the system output picker opens.
- Headphones, the system media controls and the tile use the same commands as the app. Previous and
  next mean −15 s and +30 s, and play without an episode continues the first one in the list.

## Work packages

- **WP-S, server** (Codex): everything under `server/` and the server CI.
- **WP-D, data and sync** (Gemini): `app/lib/data/`: the API client, the local database
  (`sqflite_common_ffi`), the `Library` and `SyncService` implementations, with unit tests of the
  rules above against a fake server.
- **WP-P, player and platform** (Codex): `app/lib/player/`, `app/lib/downloads/`, Android and Linux
  configuration: background playback with `audio_service` (notification, lock screen, headset and
  Bluetooth buttons, audio focus, becoming noisy), Android Auto browse tree (Rozposlouchané,
  Fronta, Stažené, Podcasty), skip back/forward in the car and on headsets, the position reports
  required by rule 5, completion and queue advance, downloads with `background_downloader`, Linux
  audio and MPRIS, app CI building the APK and the Linux bundle.
- **WP-U, user interface** (Claude): `app/lib/ui/` and texts, following the GUI mockup in
  `docs/gui/` and the e-ink rules in the specification (section 8.1), against the `core/`
  interfaces with fakes in widget tests.
- **WP-W, watch**: everything under `wear/`.
- **Orchestrator** (Claude): this contract, `core/`, `main.dart`, integration, reviews, deployment
  to the home server, data import and installation on the devices.
