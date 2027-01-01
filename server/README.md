# EasyPodcast server

Build with Go 1.27 and create a PostgreSQL database owned by a dedicated login role.
The role needs ordinary database-owner permissions. With a passwordless connection URL,
pgx reads the password from `PGPASSWORD` or a PostgreSQL password file. The
`TestPasswordlessDatabaseURL` integration test runs migrations using `PGPASSWORD`.

```sh
go build -o easypodcast .
export EASYPODCAST_DATABASE_URL='postgres://easypodcast@localhost/easypodcast?sslmode=disable'
./easypodcast migrate
./easypodcast user set-password listener
./easypodcast serve
```

The `feed` package handles fetching, parsing, previews, episode matching, directory search,
text normalization, OPML and thumbnails. The server keeps the library in PostgreSQL.
Without a server, the app reads feeds directly through the C API in `applib`, which uses
the same `feed` package.

## Configuration

| Variable | Default |
| --- | --- |
| `EASYPODCAST_DATABASE_URL` | Required PostgreSQL connection string. Connections use `jit=off` unless the string has its own `jit` parameter; `options` does not count. |
| `EASYPODCAST_LISTEN` | `:8080` |
| `EASYPODCAST_REFRESH_INTERVAL` | `1h` (Go duration) |
| `EASYPODCAST_USER_AGENT` | `EasyPodcast/<version> (+https://github.com/jiri-one/easypodcast)` |
| `EASYPODCAST_TRUSTED_PROXIES` | Empty (comma-separated IPv4 or IPv6 addresses or CIDRs) |
| `EASYPODCAST_ALLOW_PRIVATE_FEEDS` | `false` (set to `true` for local test feeds and directories) |
| `EASYPODCAST_DIRECTORY_URL` | `https://itunes.apple.com/search` (Apple's US storefront; add `?country=CZ` or another country code, or set `off`) |
| `EASYPODCAST_YOURADIO_URL` | `https://api.youradio.cz/news/v2.0/shows` (Youradio Talk fallback; set `off` to disable it) |

## Commands

- `serve` applies the migrations and starts HTTP and feed refresh. It refuses to start if the database records an unknown migration. Use HTTPS at your reverse proxy for remote access.
- `healthcheck` sends `GET /health` to `127.0.0.1` on the port from `EASYPODCAST_LISTEN`. It exits silently with 0 on HTTP 200 and exits with 1 otherwise. The endpoint requires a reachable database with all the migrations known to the binary. The request times out after 3 seconds. The scratch image runs `/easypodcast healthcheck`.
- `migrate` applies embedded migrations. Run it before the setup and import commands.
- `new-server-id` replaces the server UUID. After restoring a backup, run `easypodcast migrate` and `easypodcast new-server-id` before starting the service.
- `user set-password <name>` creates the listener or changes their password. For automation, append `--password-stdin` and supply one line on standard input.
- `devices list` prints the ID, quoted device name, creation time and last seen time in UTC. Last seen starts at login and updates on authenticated requests at most once every five minutes. Unknown times for devices created before the upgrade appear as `-`.
- `devices revoke <id>` revokes that device's token immediately. `devices revoke --all` revokes every device token. Changing the password leaves device tokens valid.
- `import-opml <file>` imports subscriptions and prints counts.

A signed-in device can add another device for the same user with `POST /api/devices` and
`{"device_name":"Watch"}`. The server returns 201 with a separately revocable `token`,
`device_id` and `server_id`.

## Reverse proxy and rate limiting

The login rate limit uses the direct peer's IP by default. For a trusted peer it reads
`X-Forwarded-For` from right to left, skipping trusted proxies and using the first address
outside the trusted set. An absent header, a malformed address in the trusted chain, or a
chain containing only trusted addresses falls back to the direct peer. Bare IPv4 and IPv6
addresses match a single host. Invalid entries are ignored. Configure Caddy to sanitize the
forwarded header and trust the tunnel peer when Caddy receives connections from Cloudflare.

Login allows five failures per minute per IPv4 address or IPv6 /64. Across all clients, it
allows 20 failures per minute and 200 per 24 hours. A limited login returns 429 with
`Retry-After`. The global limit blocks new logins. Existing device tokens continue to work.
Restarting the server clears the counters.

## Feed refresh and limits

`POST /api/refresh` queues a manual pass over all subscriptions or joins one already queued
or running. It returns 202 with the same in-memory status as `GET /api/refresh`. The total
is zero until the feeds are listed. Done counts every finished attempt, including failures
and skips. Both counts return to zero at the end. Scheduled passes do not report progress.

`POST /api/podcasts/{id}/refresh` fetches one subscribed feed regardless of when it is due.
It returns 204 when the attempt ends, including feed failures recorded in `last_error` with
backoff. It returns 404 for a missing or unsubscribed podcast and 504 if the request times out.
The status at `GET /api/refresh` tracks only the manual pass over all feeds.

`PUT /api/podcasts/{id}/feed` moves a subscription to a new feed address. The server matches
episodes as in a refresh, keeping episode IDs, listening history and the queue, and keeps earlier
addresses as aliases. It refuses an unusable feed, an address that belongs to another podcast,
or a feed with no episode in common when the podcast already has stored episodes.

`POST /api/podcasts/import` adds a podcast with its episodes from the app without fetching the
feed. A request may have up to 1 MiB, so the app sends a long podcast in parts. A podcast may
hold up to 50,000 episodes and as many ambiguous GUIDs.

Feed fetches require public addresses, including after DNS resolution and redirects. A feed may
contain up to 10,000 items, 250,000 elements and 64 MiB of decompressed data. Titles, authors
and media types are cut to 2 KiB. A GUID, validator or permanent redirect target that is longer
or not valid UTF-8 is ignored, and so is an address over 8 KiB in the feed. The base addresses
and namespaces in scope of one element may take 2 KiB, with 20 bytes for each namespace. The
fetch and parse budget is 60 seconds, excluding waits for a request or parser slot. Up to eight
requests run at once and up to three read and parse bodies. Background refresh leaves one slot
of each kind available for previews, subscriptions, feed changes and single-podcast refreshes.
Responses larger than 8 MiB are read past that threshold and parsed one at a time. Each preview,
subscription, feed change or single-podcast refresh has an overall 80-second limit.
Automated feed updates can store up to 50,000 episodes per podcast, including archived
episodes. A refresh that would exceed these limits records an error and preserves the stored
episodes and their states.
HTTP OPML imports use four workers and have 80 seconds to finish. The result lists feeds
that need another import attempt.

## Podcast directory

`GET /api/directory?q=nocni+vlak` searches Apple's directory first. After a successful Apple
search with no match, the server asks Youradio Talk when the fallback is enabled and puts its
matches before the Apple results. For a match, every query word must occur somewhere in the
title or author, ignoring case and diacritics. The response has up to 25 results. If Youradio
fails, the server returns Apple's list with 200. Both requests share an 8-second deadline.
The directories receive only the search text and the server's User-Agent. The server neither
caches nor logs searches. See `docs/architecture.md` for the API contract.

`GET /api/podcasts/preview?feed_url=<address>` reads a found podcast's feed for the app's
preview and stores nothing.

## Episode thumbnails

`GET /api/episodes/{id}/thumbnail?image=<address>` returns the middle square of the episode's own
image, the part a podcast's episode list in the app shows, as a JPEG of at most 128 × 128 pixels.
That list then never downloads the publisher's full-size image. The app keeps thumbnails under the
image address it knows, so `image` must match the episode's current address; when it differs, or the
episode has no image, the reply is 404. The server fetches at most two images at a time, with its
User-Agent, from public addresses only as for feeds, and gives up 20 seconds after a fetch's turn
comes. A large image takes hundreds of megabytes to decode, so it decodes one image at a time and
returns the memory right after. It reads JPEG, PNG, GIF and WebP of at most 16 MiB and 16,777,216
pixels (the area of 4096 × 4096), refuses JPEGs with more than 64 scans, turns JPEGs by their EXIF
orientation, puts transparent areas on white and never enlarges a smaller image. Up to 8 MiB of
thumbnails stay in memory until the server restarts. An image that fails to load, is too large or
cannot be read returns 502.

## Search and sync behavior

`GET /api/podcasts/{id}/search?q=tomas+roud` takes the usual bearer token and searches
one podcast. Every whitespace-separated term must appear in the title or plain-text
description. Matching ignores case and diacritics. The response is `{"episode_ids": [...]}`
in episode list order, with up to 200 IDs. A query with fewer than two characters after
trimming whitespace returns 400. An unknown podcast returns 404.

`GET /api/search?q=tomas+roud` applies the same rules to all subscribed podcasts and returns
up to 100 episode IDs, newest first, with undated episodes last. It leaves out episodes with
every term in the title, because the app matches titles itself.

Both endpoints accept an optional `played` parameter and apply it before their result limits.
`played=true` selects episodes with stored status `played`. `played=false` selects all other
episodes, including ones with no stored state, in progress, and dismissed. Omit `played` to
search all states. An empty, repeated, or invalid value returns 400.

`GET /api/state`, `POST /api/state`, and `GET /api/episodes/{id}/state` carry `duration_ms`
as an integer or `null`. The duration comes from the player. A strictly newer state replaces
the entire record, including its duration. Requests that omit the field supply `null`.

Login and both `/api/state` methods return `server_id`. Clients send their stored UUID on
each state push. A mismatch returns 409 with the current `server_id`. A changed UUID tells
the client to discard its local copy and pending changes and fetch the library and state
again. `GET /api/state` supports `ETag` and `If-None-Match`. A matching validator returns 304
with an empty body. With `Prefer: wait=N` (whole seconds, at most 60) and a matching validator,
the server holds the request until a state change commits (200 with the full state and its new
`ETag`) or N seconds pass (304). Every 200 and 304 reply to a valid wait carries
`Preference-Applied: wait=N`, so a client can tell that the server supports waiting.

A state push skips episode states or a queue dated more than 24 hours ahead of the server
clock. The 200 response lists those episode IDs and `"queue"` for a skipped queue in `future`.
The client keeps them pending and repairs their timestamps before retrying when possible.

## Episodes for the watch

`PUT /api/episodes/{id}/watch` picks an episode for the watch. Picking it again keeps its
place, and picking a played or dismissed one starts it from the beginning.
`DELETE /api/episodes/{id}/watch` ends the pick, as does a newly stored `played` or `dismissed`
state. Both commands return 204 on success and 404 for an unknown episode.

The watch reports all its complete downloads with `PUT /api/watch` and a body such as
`{"downloaded":[42,7]}` or `{"downloaded":[]}`. The server returns 204, or 400 without the list.
`GET /api/state` returns `watch` with `picked` in the order chosen and `downloaded` from the
most recently added device that has reported. Signing out or revoking a device removes its
report. With no reports left, `watch` is `null` and the picks stay for the next watch.

## Local API check

For a local API check, send the login JSON from a file with mode `0600`. It contains
`username`, `password`, and `device_name`. The following example uses `jq`.

```sh
token=$(curl -fsS http://localhost:8080/api/login \
  -H 'Content-Type: application/json' --data-binary @login.json | jq -er .token)
curl -fsS http://localhost:8080/api/state -H "Authorization: Bearer $token"
```

## Tests

Run `go vet ./...` and `go test -race ./...`. Set `EASYPODCAST_TEST_DATABASE_URL` to a dedicated
test database. The test login needs permission to create a disposable role and database
for the migration privilege check.
