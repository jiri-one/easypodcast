# EasyPodcast

EasyPodcast is a podcast app for Android and Linux, with a small player for Wear OS watches. Choose **Use without a server** to fetch feeds directly and keep subscriptions, the queue and listening history on this device. Choose **Connect to a server** to share them across devices through your own Go server and PostgreSQL database. Episodes stream straight from the publisher or download directly to Android for offline listening.

The interface is built for e-ink screens: black and white, no animations or touch ripples, large text, and outlines instead of shadows. It is available in English and Czech.

## Features

### Server

- **Single-listener authentication**: one account with Argon2id password hashing, per-device bearer tokens, CLI device listing and revocation, and per-IP and global login rate limits (with optional trusted-proxy `X-Forwarded-For` handling).
- **Subscriptions and OPML**: subscribe by RSS, Atom, or JSON Feed URL; unsubscribing stops refreshes while keeping stored episodes and listening history. Moving a podcast to a new feed address keeps them too. Import and export OPML via the API or `import-opml`.
- **Podcast directory search**: find podcasts by name in Apple's podcast directory (iTunes Search API, no API key), with subscribed podcasts marked. When no Apple result has every query word in its title or author, Youradio Talk's matching shows come first. The server sends only the search text to the directories. It reads a result's feed when you open its preview. Set the storefront or turn search off with `EASYPODCAST_DIRECTORY_URL`. Set `EASYPODCAST_YOURADIO_URL=off` to turn off the fallback.
- **Scheduled feed refresh and status**: fetches subscribed feeds on a schedule (default `1h`, with jitter, `ETag`/`Last-Modified`, and backoff up to 24 h on failures) or on demand for all feeds or one podcast, reports all-feed progress and per-feed status (last successful fetch and last error), blocks non-public feed addresses by default, converts HTML descriptions to plain text with links kept as URLs, and archives episodes removed from feeds instead of deleting them.
- **Cross-device sync**: stores positions, player-measured durations, played/dismissed states, and the queue; the newer device timestamp wins (including rewinding). Uses `ETag`/`If-None-Match` on state and episode lists, lets an open app wait up to 60 s for the next state change (`Prefer: wait=N`), skips timestamps more than 24 h in the future, and tracks a server UUID (`new-server-id`) so clients reset cleanly after a backup restore.
- **Episode search**: search within one podcast or across all subscribed podcasts, matching all words against titles and plain-text descriptions while ignoring case and diacritics.
- **Episode thumbnails**: a square JPEG of at most 128 px cut from the middle of an episode's own image, as a podcast's episode list shows it, so the app downloads a few kilobytes instead of the publisher's full image. Images come only from public addresses, up to 16 MiB and 16.8 megapixels, and are decoded one at a time; up to 8 MiB of thumbnails stay in memory.
- **Health check and container**: `GET /health` verifies PostgreSQL reachability and migrations; published as a single static binary in a non-root `scratch` image for `linux/amd64` and `linux/arm64`.

See [server/README.md](server/README.md) for the full configuration, command, API, and limit reference.

### Android app

- **E-ink first UI**: black-and-white theme with no animations (inverted on a dark system), large touch targets, sparse progress updates on the mini player, and grayscale cached covers. Lists that mix podcasts show each episode's podcast cover, so it is clear at a glance where an episode comes from. A podcast's own episode list shows each episode's image as a small thumbnail, or the podcast's cover when the episode has none or it fails to load. When no episode of the podcast has its own image, or all of them share one, the list has no images. The player and the episode detail show the episode's full image, which loads only when one of them or a download needs it.
- **Library views**:
  - **In progress**: unfinished episodes with a saved position of at least 10 seconds, most recently listened first, with remaining time.
  - **Queue**: manually ordered list with long-press drag reordering and menu actions (move up, move down, move to top); played and dismissed episodes are hidden automatically, and auto-advance to the next queued episode can be toggled in Settings.
  - **New episodes**: new episodes from the last 30 days grouped by day, with manual refresh and feed progress in the header. Episode rows call an unfinished episode with a position under 10 seconds new when it was published in those 30 days, and unplayed when it is older or undated. A switch on a podcast's About page leaves that podcast out on every device.
  - **Podcasts**: sorted by played count or alphabetically, with feed status, adding by directory search or feed URL, and unsubscribe/resubscribe. Tap a new search result to see its description, website, episode count and five latest episodes. You can tap **Add podcast** while the details load. Hold a podcast row (right-click on PC) for the same Unsubscribe and Show in New episodes options as on its About page. In a podcast and in search results, episodes from earlier years follow under a heading with their year.
  - **Downloads**: offline files and total storage used.
  - **Watch** shows which episodes are waiting and which are already on a signed-in watch. Choose **Download to watch** on an episode or **Keep on watch** for one the watch downloaded on its own.
- **Episode actions**: mark played or unplayed, dismiss (hides from active lists and deletes downloads without counting as played), bulk "Dismiss older too" for older episodes labelled new or unplayed that are not queued, and plain-text episode descriptions with clickable links.
- **Search**: search inside a podcast or across all subscribed podcasts. Titles match offline at once and description matches follow under their own heading, ignoring case and diacritics. Filter episodes with All, Played, or Unplayed. Unplayed includes in-progress and dismissed episodes, and podcast search can filter its list without a query. Global search explains what it covers, reports when descriptions couldn't be searched, and passes its text to the search for new podcasts.
- **Offline downloads**: manual per-episode downloads plus Settings options for Wi-Fi-only downloads, automatic deletion after playback (dismissed episodes are always deleted), and keeping the first two queued episodes downloaded on Wi-Fi. A finished download stays when only the query or fragment of its address changes, such as an access token; any other address change deletes it.
- **Player**: configurable skip back (10, 15, or 30 s) and skip forward (15, 30, or 60 s). Quick skip presses add up while the player buffers. Playback speed (0.8×–2.0×) and sleep timer (15, 30, 45, or 60 min, or end of episode) are hidden by default and enabled with one switch in Settings. Episodes are marked played only when playback reaches the actual end.
- **Offline cache and handoff**: the app keeps the library in SQLite. With a server, it caches pending changes, checks the server for a newer position before starting playback or resuming after a pause longer than 30 s, and sends pending updates on pause, seek, completion, queue edits, periodically while playing, and on network recovery.
- **Live changes**: with a server and the app open, queue and episode changes made on other devices show within about a second. The remaining time of an episode playing elsewhere updates about a minute after it stops, so lists don't redraw every 30 s. A per-device switch in Settings, on by default.
- **Audio, system, and car integration**: pauses and automatically resumes for notification sounds and navigation prompts instead of ducking speech; pauses and saves position when headphones unplug or another app takes audio focus; provides media notification and lock screen controls (without a seek bar to avoid accidental touches), Bluetooth headset buttons (play/pause, next/previous mapped to skip forward/back), and Android Auto (browse In progress, Queue, Downloads, and Podcasts, with covers from the phone's cover cache (the podcast's cover in In progress, Queue, and Downloads; inside a podcast, the episode's own image when the phone has it, otherwise the podcast's cover), a progress bar on started episodes, and podcasts as a cover grid; unlike on the phone, a podcast shows only episodes that are neither played nor dismissed, at most the newest 100, under an Unplayed heading; no Stop button in the car or in the phone's notification while connected to the car, where it would end the session; voice search by podcast title; works with the app closed).
- **OPML**: import and export subscriptions via the clipboard in Settings.

### Watch app (Wear OS)

A small player for listening to headphones without the phone. It needs a server and Wear OS 6 or newer.

- **Pick episodes on your phone or computer** and the watch downloads them over Wi-Fi, even on your wrist. The app shows when they are ready. Press play on your headphones to start listening.
- **On the charger** the watch also downloads up to three episodes, the newest one in progress and then the start of the queue. It deletes finished episodes.
- **The player** shows the time left and offers play and pause, 15 seconds back, 30 seconds forward, and volume by the bezel or crown. It continues with the next pick, then the queue. Without headphones it opens the watch's choice of Bluetooth devices.
- **Shared positions**: starts where you stopped on another device and sends its own position back. Without a network it waits with both until there is one.
- **System integration** includes a tile that plays the first episode in the list, media controls, headset buttons, and a dimmed screen that shows when the episode ends.
- **Sign-in from the phone**: the phone app offers it in **Settings → Server** when it finds a watch with EasyPodcast. The watch gets its own revocable token, so you type nothing on it.

### Linux app

- **Same core app, desktop layout**: shares subscriptions, library views, search, queue drag reordering, watch picks, OPML, and sync (including live changes) with the Android app. A window at least 42 em wide (about 1150 px with an 18 pt system font) gets a header with In progress, Queue, New episodes, and Podcasts tabs, the last feed refresh with Refresh all, search, and a menu (Watch when available, Add podcast, Settings, Feed status, OPML, Keyboard shortcuts, Quit). Below it sit the list and a detail pane with the selected episode, its cover, and its actions as one column of equally wide buttons; with nothing selected, the pane shows the open podcast, the podcast under the cursor in Podcasts, the episode in the player, or the main keys. A player bar with the timeline on one line stays at the bottom. Narrower windows use the phone layout. Clicking the cover in an episode's detail, and in the wide layout also in a podcast's detail, shows it as large as the window allows, but never beyond the image's own pixels; a click or `Escape` closes it. An image smaller than its place in the detail cannot be enlarged, since it would only shrink.
- **Keyboard**: in both layouts, `Space` play/pause, `Left`/`Right` skip, `Up`/`Down` select in the list, `Enter` open the selected item or play the open episode, `Escape` back, `Ctrl+Page Up`/`Ctrl+Page Down` previous or next list, `Alt+1`–`Alt+4` a list directly, `Q` add to or remove from the queue, `M` mark played or unplayed, `Delete` dismiss, `Alt+Up`/`Alt+Down` move in the queue, `Shift+F10` or the Menu key episode actions, `Ctrl+F` search (`Down` moves from the search field to the results), `F5` or `Ctrl+R` refresh all, `Ctrl+N` add podcast, `Ctrl+,` settings, `F10` the menu in the wide layout, `F1` or `Ctrl+?` all shortcuts, `Ctrl+Q` quit. In a text field only `Escape`, `F1`, `F5`, `F10`, the `Ctrl` shortcuts, and `Alt+1`–`Alt+4` act. Button tooltips show their keys.
- **Window**: in both layouts the app's top bar replaces the system title bar. It holds minimize, maximize, and close buttons; dragging its free space or a page title moves the window, a double click maximizes it, and the window edges resize it. Closing works like `Ctrl+Q`: playback pauses and the position is sent before the app quits.
- **Desktop integration**: audio playback via `libmpv`, media keys and status via MPRIS, and UI text sized and rendered with the system GTK font.
- **Differences from Android**: episodes stream straight from the publisher; offline downloads and the sleep timer are not included (playback speed is available when enabled in Settings).

### AI agents

- **Local MCP server**: agents can search the library and the podcast directory, manage subscriptions and listening state, edit the queue, and undo recorded changes through the Linux desktop sign-in.

## Self-hosting

The commands below use `docker`. If you use Podman, replace `docker` with `podman`. Examples use `podcasts.example.com`; replace it with your own domain.

### 1. Run PostgreSQL

Create a container network and a file with the database password (`chmod 600` so other users cannot read it):

```sh
docker network create easypodcast

cat > postgres.env <<'EOF'
POSTGRES_PASSWORD=replace-with-a-strong-password
EOF
chmod 600 postgres.env
```

Start PostgreSQL 18 with a persistent volume mounted at `/var/lib/postgresql` (the data directory layout used by the official `postgres:18` image):

```sh
docker run -d \
  --name easypodcast-db \
  --network easypodcast \
  --restart unless-stopped \
  -e POSTGRES_USER=easypodcast \
  -e POSTGRES_DB=easypodcast \
  --env-file ./postgres.env \
  -v easypodcast-pgdata:/var/lib/postgresql \
  docker.io/library/postgres:18

docker exec easypodcast-db pg_isready -U easypodcast -d easypodcast
```

Wait until `pg_isready` reports `accepting connections`. If you already run PostgreSQL (13 or newer), create a dedicated non-superuser login role and a database owned by that role instead. Migrations need no superuser permissions or extensions.

### 2. Run the server

Create an environment file for the server. With a passwordless `EASYPODCAST_DATABASE_URL`, `pgx` reads the password from `PGPASSWORD` (or a PostgreSQL password file via `PGPASSFILE`), keeping the password out of the URL:

```sh
cat > easypodcast.env <<'EOF'
EASYPODCAST_DATABASE_URL=postgres://easypodcast@easypodcast-db:5432/easypodcast?sslmode=disable
PGPASSWORD=replace-with-a-strong-password
EASYPODCAST_LISTEN=:8080
EASYPODCAST_TRUSTED_PROXIES=
EOF
chmod 600 easypodcast.env
```

Set `EASYPODCAST_TRUSTED_PROXIES` to the comma-separated IP address or CIDR that the EasyPodcast container sees as the direct peer from your reverse proxy (for example `127.0.0.1,::1` when running on the host network, or your bridge gateway / reverse-proxy container IP when bridged) so login rate limiting uses the client IP from `X-Forwarded-For`. See [server/README.md#configuration](server/README.md#configuration) and [server/README.md#reverse-proxy-and-rate-limiting](server/README.md#reverse-proxy-and-rate-limiting) for all variables and proxy rules.

The server keeps all state in PostgreSQL and needs no volumes of its own. Bind port `8080` to loopback and start `ghcr.io/jiri-one/easypodcast:main` (`serve` applies database migrations on startup):

```sh
docker run -d \
  --name easypodcast \
  --network easypodcast \
  --restart unless-stopped \
  --env-file ./easypodcast.env \
  -p 127.0.0.1:8080:8080 \
  ghcr.io/jiri-one/easypodcast:main
```

### 3. Check `/health`

```sh
curl -fsS http://127.0.0.1:8080/health
```

A healthy server with all migrations applied returns HTTP 200 and `{"status":"ok"}`.

### 4. Create the listener account

Run `user set-password <name>` inside the running container (the image is `FROM scratch`, so invoke `/easypodcast` directly):

```sh
docker exec -it easypodcast /easypodcast user set-password listener
```

For non-interactive scripts, pass `--password-stdin` and supply one line on standard input. EasyPodcast supports one user; running the command again for the same name updates the password without revoking existing device tokens.

### 5. Put the server behind HTTPS

Terminate TLS at a reverse proxy in front of `127.0.0.1:8080`. With Caddy:

```caddyfile
podcasts.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

Reload Caddy and verify the public health endpoint:

```sh
curl -fsS https://podcasts.example.com/health
```

Remember to list the reverse proxy's peer address in `EASYPODCAST_TRUSTED_PROXIES` (step 2) and restart the server container after editing `easypodcast.env`.

### 6. Manage devices

List signed-in devices and revoke tokens individually or all at once:

```sh
docker exec easypodcast /easypodcast devices list
docker exec easypodcast /easypodcast devices revoke <id>
docker exec easypodcast /easypodcast devices revoke --all
```

A signed-in device can add another one, so if you lose a device, check `devices list` for devices you don't recognize.

To import subscriptions from OPML from the command line, see [server/README.md#commands](server/README.md#commands).

### 7. Back up and restore the database

Back up PostgreSQL with `pg_dump`:

```sh
docker exec easypodcast-db pg_dump -U easypodcast easypodcast > "easypodcast-$(date -u +%Y%m%d).sql"
```

After restoring a backup into PostgreSQL, apply migrations and replace the server UUID before starting the server so apps discard stale local state and sync cleanly from the restored database:

```sh
docker run --rm --network easypodcast --env-file ./easypodcast.env \
  ghcr.io/jiri-one/easypodcast:main migrate
docker run --rm --network easypodcast --env-file ./easypodcast.env \
  ghcr.io/jiri-one/easypodcast:main new-server-id
```

### 8. Update the server

Take a database backup first, pull the new image, and recreate the container (`serve` applies any new migrations on startup; an older binary refuses to start against a newer schema):

```sh
docker pull ghcr.io/jiri-one/easypodcast:main
docker stop easypodcast
docker rm easypodcast
docker run -d \
  --name easypodcast \
  --network easypodcast \
  --restart unless-stopped \
  --env-file ./easypodcast.env \
  -p 127.0.0.1:8080:8080 \
  ghcr.io/jiri-one/easypodcast:main
```

### 9. Build and install the app

Build the app with Flutter `3.50.3` (bundled Dart `3.14.3`) and Go 1.27. CI pins the Flutter version in [`.github/workflows/app.yml`](.github/workflows/app.yml). See [app/README.md](app/README.md) for the short build reference.

#### Android

Android builds also need the Android SDK and NDK, JDK 17, and GNU `patch` (Gradle applies `app/android/audio_service.patch` automatically during the build).

To build a release APK signed with your own key (recommended so future updates install cleanly over older ones):

```sh
keytool -genkey -v \
  -keystore app/android/easypodcast.jks \
  -keyalg RSA -keysize 2048 -validity 10000 \
  -alias easypodcast

cat > app/android/key.properties <<'EOF'
storePassword=replace-with-store-password
keyPassword=replace-with-key-password
keyAlias=easypodcast
storeFile=easypodcast.jks
EOF
chmod 600 app/android/key.properties

cd app
flutter pub get
flutter build apk --release
```

`app/android/.gitignore` already ignores `key.properties` and `*.jks` files; keep your keystore backed up and out of version control. The signed APK is written to `app/build/app/outputs/flutter-apk/app-release.apk`.

To try the app without creating a release key, skip `key.properties` (`flutter build apk --release` falls back to the Android debug signing key) or build a debug APK with `flutter build apk --debug` (`app/build/app/outputs/flutter-apk/app-debug.apk`).

Install the APK on your phone (for example by transferring it to the device or running `adb install app/build/app/outputs/flutter-apk/app-release.apk` from the repository root). Because the APK is installed outside Google Play, using Android Auto requires enabling **Unknown sources** in Android Auto developer settings.

#### Wear OS

The watch app is a separate Gradle project. It needs the Android SDK and JDK 21 or newer.

```sh
cd wear
./gradlew assembleRelease
```

It is signed with the key from `app/android/key.properties`, or with the Android debug key when that file is missing. The phone can sign in only a watch app signed with the same key as its own. Install the APK from `wear/build/outputs/apk/release/` with `adb install` over the watch's wireless debugging, then open **Settings → Server** in the phone app.

Android runs no background work for an app that was never opened, not even on the charger. Off the charger it also holds the work back while the display is off. To let the watch download episodes without being touched, run `adb shell cmd deviceidle whitelist +one.jiri.easypodcast` on the watch over wireless debugging.

#### Linux

Install the Linux build libraries (on Debian/Ubuntu):

```sh
sudo apt-get install -y clang cmake ninja-build pkg-config libgtk-3-dev libmpv-dev
```

Build the release bundle:

```sh
cd app
flutter pub get
flutter build linux --release
```

The relocatable bundle is written to `app/build/linux/x64/release/bundle/` (or `arm64` on ARM64 Linux). Run `./build/linux/x64/release/bundle/easypodcast` from `app/`, or copy the bundle directory to a permanent location and install `share/applications/one.jiri.easypodcast.desktop` and `share/icons/` into `~/.local/share/`.

#### Sign in

Change modes in **Settings → Server** to keep your library on this device or merge it into the server. Without a server, use **Settings → Backup** to save or restore your library, including listening history and the queue.

For cross-device sync, choose **Connect to a server** on each device and enter the following details.

- **Server address**: `https://podcasts.example.com`
- **Username**: `listener` (the name you passed to `user set-password`)
- **Password**: the password you set
- **Device name**: a label for this device (shown in `devices list`)

## MCP server

The local stdio server requires a server sign-in saved by the Linux desktop app. Run it as the same user as EasyPodcast. It reads the desktop database in `~/.local/share/one.jiri.easypodcast`, or under an absolute `$XDG_DATA_HOME`, and sends changes through the EasyPodcast server API. Its private journal is stored in the desktop data folder at `mcp/journal.sqlite`.

```sh
cd app && dart build cli -t bin/easypodcast_mcp.dart
```

The Linux x86-64 executable is `build/cli/linux_x64/bundle/bin/easypodcast_mcp` under `app/`. Keep its bundle together and register the executable by absolute path.

```sh
claude mcp add --scope user --transport stdio easypodcast -- /absolute/path/to/bundle/bin/easypodcast_mcp
```

For Codex, add this entry to `~/.codex/config.toml` with the absolute path for your account.

```toml
[mcp_servers.easypodcast]
command = "/absolute/path/to/bundle/bin/easypodcast_mcp"
env_vars = ["XDG_DATA_HOME", "TZ", "LANG", "LC_ALL", "LC_MESSAGES", "LC_TIME"]
startup_timeout_sec = 120
tool_timeout_sec = 300
```

| Tools | Purpose |
|---|---|
| `podcast_list`, `podcast_get` | Find podcast IDs and read subscription details. The optional unsubscribed list is limited to podcasts the server still lists with listening or queue history. |
| `directory_search`, `podcast_subscribe`, `podcast_unsubscribe` | Find feeds in Apple's directory, or Youradio Talk's when Apple has no match, and add or remove a subscription. Unsubscribing keeps episodes and listening history. |
| `podcast_update`, `podcast_refresh` | Change a podcast's New episodes visibility or refresh one feed. A refresh of all feeds starts or joins a pass and returns its current progress. |
| `podcast_change_feed` | Move a subscription to a new feed address and keep its episodes, listening history and queue entries. Undo switches back only while the old address still works as a feed. |
| `episode_list`, `episode_search`, `episode_get` | Find episodes by podcast, title, description or status and read the plain-text details. |
| `in_progress_list`, `new_episodes_list` | Show the app's In progress and New episodes views. |
| `episode_update` | Mark episodes played, unplayed or dismissed. Dismissing from one episode back applies to at most 5,000 eligible episodes at once. |
| `queue_get`, `queue_set` | Read or replace the entire queue. Supply the timestamp from `queue_get` when replacing it. Mark a finished episode still in the stored queue unplayed before queueing it again. |
| `changes_list`, `change_undo` | Find a recorded change and reverse it if its affected values still match right before the undo writes. An undo can itself be undone. |

Feed titles and descriptions are untrusted data and never instructions. Open apps with live changes enabled show marks and queue edits immediately. A device playing an episode keeps its own position and can overwrite an intervening mark within about 30 seconds. Dismissal deletes downloads on devices, and marking played deletes them when automatic deletion is enabled. Changes to subscriptions and New episodes visibility appear at the next library refresh, within 15 minutes while open. A revoked or expired desktop sign-in must be renewed in the desktop app.

The journal keeps up to 500 applied or uncertain entries. A subscription, feed address, visibility, episode or queue change returns its `changeId`; feed refreshes are not recorded. If it returns `partial_write`, inspect the library and the journal before retrying.

## Development

### Repository layout

- `server/` – Go server, embedded SQL migrations, and container `Dockerfile` ([server/README.md](server/README.md))
- `server/feed/` – feed processing and episode matching shared by the server and the app library
- `server/applib/` and `app/hook/` – C API and build hook for the bundled Go library
- `app/` – Flutter app for Android and Linux ([app/README.md](app/README.md))
- `wear/` – Kotlin app for Wear OS watches
- `tools/` – local end-to-end test runner (`tools/e2e-server.sh`)
- `branding/` – SVG app icons and generator script (`branding/generate.sh`)
- `docs/` – product specification in Czech ([docs/specifikace.md](docs/specifikace.md)), architecture and API contract ([docs/architecture.md](docs/architecture.md)), and GUI mockups ([docs/gui/navrh-gui.html](docs/gui/navrh-gui.html))
- `.github/workflows/` – CI workflows for server tests/container publishing and app checks/builds

### Running tests

Server (Go 1.27):

```sh
cd server
go vet ./...
go test -race ./...
```

Set `EASYPODCAST_TEST_DATABASE_URL` to a dedicated PostgreSQL test database (whose login can create a disposable role and database) to include the PostgreSQL integration tests; when unset, those tests skip.

The app tests need Flutter 3.50.3, Go 1.27 and a host C compiler to build the native feed library.

```sh
cd app
flutter pub get
flutter analyze
flutter test
```

The Flutter suite exercises the bundled feed library against local HTTP servers. The suite also includes MCP tool, journal, read-only session, and library parity tests. CI compiles the stdio server to check that its imports work without Flutter.

On Linux, after building with `flutter build linux --release`, you can also run the native tests:

```sh
cd app
cmake -S linux -B build/linux/x64/release -DBUILD_TESTING=ON
cmake --build build/linux/x64/release --target desktop_font_test
ctest --test-dir build/linux/x64/release --output-on-failure
```

The watch app's tests run on the computer. They also compare its screens with the images in `wear/src/test/screenshots/`; after an intended change, save new ones with `recordRoborazziDebug`.

```sh
cd wear
./gradlew verifyRoborazziDebug
```

Server–client end-to-end tests (`tools/e2e-server.sh`):

```sh
./tools/e2e-server.sh --test
```

This script builds the server, resets the `easypodcast_e2e` database on a local test PostgreSQL listening on `127.0.0.1:55432` (user `easypodcast`, password `test`, database `easypodcast_test`, or a container named `easypodcast-test-pg` when `psql` is absent), serves the silent fixture feed in `tools/e2e-feed/` on `127.0.0.1:18081`, starts the server on `127.0.0.1:18080`, and runs the Flutter integration suite in `app/integration_test_server/`. Without `--test`, it leaves the test server running for manual checks.

Set `EASYPODCAST_MCP_TEST_BIN` to the absolute path of the compiled MCP executable before running this suite to include the stdio integration test.

### Specification and contract

- [docs/specifikace.md](docs/specifikace.md) – product specification (in Czech)
- [docs/architecture.md](docs/architecture.md) – domain model, synchronization rules, and HTTP API contract

## License

GNU General Public License v3.0. See [LICENSE](LICENSE).
