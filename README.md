# Lyrics

Live synced lyrics on a car's CarPlay dashboard, driven by whatever is
playing on the Mac. It works with any music app that publishes
macOS Now Playing info, including ones that don't expose an API (e.g. an
unofficial Spotify web client).

## How it works

iOS doesn't let an app read what another app is playing, but macOS does. So
the Mac reads Now Playing and hands it to the phone through a private GitHub
Gist.

```
Music app (Mac)
  -> macOS Now Playing (private MediaRemote API)
  -> mac-relay/update_nowplaying.sh   polls every 0.25s
  -> private GitHub Gist              nowplaying.json, written on track change/seek/pause
  -> iPhone app                       polls the gist (1s, 0.25s in bursts)
       -> LRCLIB / Lyrics.ovh         synced lyrics, plain-text fallback
       -> Transliteration / Gemini    optional display modes
  -> ActivityKit Live Activity        updated on each line change
  -> CarPlay Dashboard                iOS surfaces the Live Activity itself
```

1. **Mac relay** (`mac-relay/nowplaying_relay.py`, launched by
   `update_nowplaying.sh`) reads title, artist, position, duration and playback
   rate through the helper library that ships with `nowplaying-cli`. (The CLI's
   own `get elapsedTime` loses the reading's timestamp and prints 0.) It
   PATCHes a private gist when the track changes, or when the position the
   phone is extrapolating is off by more than 0.4s, e.g. after a seek. A pause
   has to last about 5 seconds before it counts, so brief blips don't flash
   "Paused" on CarPlay.
   It runs as a long-lived loop under launchd (`KeepAlive`), because
   `StartInterval` firings get coalesced by macOS and made new songs feel slow.
2. **`NowPlayingGistClient`** polls the gist with an authenticated API request
   plus a cache-busting query parameter (GitHub caches unauthenticated and raw
   responses for a minute or more).
3. **`LyricsSyncEngine`** detects track changes, fetches lyrics, and picks the
   current line from the elapsed time, ticking every 0.1s. The
   **Lyrics timing** control in the app shifts lyrics earlier or later to
   cover audio and display delays the app can't measure (Bluetooth, CarPlay).
4. **LRCLIB** (free, no key) supplies synced lyrics. **Lyrics.ovh** (free, no
   key) is a plain-text fallback when LRCLIB has nothing for a track.
5. **`SilentAudioKeepAlive`** loops a silent audio buffer under the `.playback`
   category with `.mixWithOthers`, so the app isn't suspended in the background
   and keeps updating the Live Activity. It handles interruptions and route
   changes (calls, CarPlay reconnecting, Bluetooth switching).
6. **`LiveActivityController`** owns the ActivityKit `Activity`, and the
   `LyricsWidget` extension renders it. iOS shows it on the CarPlay Dashboard
   on its own; the app never talks to CarPlay directly.

[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) covers the timing model, design decisions and failure handling.

## Try the relay without a Mac or iPhone

```bash
python3 mac-relay/demo.py
```

This runs the real relay logic against a scripted listening session. It needs no gist, token or music app:

```
   0.00s  First Song starts
   0.00s    -> gist write (start): First Song at 0s
  30.00s  listener seeks ahead to 1:30
  30.00s    -> gist write (drift): First Song at 90s
  45.00s  paused for 2 seconds (too short to show as paused)
  47.00s  resumed
  47.00s    -> gist write (drift): First Song at 105s
  60.00s  skipped to Second Song
  60.00s    -> gist write (state): Second Song at 0s
  80.00s  paused
  85.00s    -> gist write (state): nothing playing
 100.00s  resumed
 100.00s    -> gist write (state): Second Song at 20s

480 checks of the player, 6 gist writes
```

## Project layout

| Path | Purpose |
| --- | --- |
| `Lyrics/` | Main app: sync engine, API clients, Live Activity controller, UI |
| `LyricsWidget/` | Widget extension that renders the Live Activity |
| `Shared/` | Code shared by both targets (`TrackMatch`, activity attributes) |
| `LyricsTests/` | Unit tests |
| `mac-relay/` | Mac script, its demo and tests, and a launchd plist example |
| `docs/` | Architecture notes |
| `project.yml` | XcodeGen spec; the `.xcodeproj` is generated from it (not committed) |

## Setup

### 1. GitHub gist and token

1. Create a **secret gist** containing a file named `nowplaying.json` (any
   placeholder content is fine, e.g. `{}`). Copy its ID from the URL.
2. Create a GitHub personal access token with the `gist` scope.

### 2. Secrets for the iOS app

Copy `Lyrics/Secrets.xcconfig.example` to `Lyrics/Secrets.xcconfig` and fill in
`GITHUB_TOKEN`, `NOW_PLAYING_GIST_ID`, `DEVELOPMENT_TEAM` (your Apple
Developer Team ID, used for signing) and `APP_BUNDLE_ID` (any ID unique to you). Do not commit `Secrets.xcconfig`.

`GEMINI_API_KEY` is optional and only needed for the Translated display mode
(see below). Get a free key at https://aistudio.google.com/apikey (no card
required for the free tier). Without it, Original and Transliterated still work.

### 3. Mac relay

```bash
brew install nowplaying-cli

export GITHUB_TOKEN=...
export NOW_PLAYING_GIST_ID=...
bash mac-relay/update_nowplaying.sh
```

To run it at login, copy the `.plist.example` file in `mac-relay/` to
`~/Library/LaunchAgents/` (dropping the `.example` suffix), fill in the token
and gist ID, and set the script path to where the repo lives on your Mac, then:

```bash
launchctl load ~/Library/LaunchAgents/<plist file name>
```

The relay logs timing to `/tmp/lyrics_nowplaying_timing.log`.

### 4. Build and run the app

1. Run `xcodegen generate` (`brew install xcodegen` if needed), then open the
   generated `Lyrics.xcodeproj` in Xcode. The `.xcodeproj` is not committed,
   so if you change target or capability config, edit `project.yml` and
   regenerate instead of editing the `.xcodeproj` by hand.
2. Set `APP_BUNDLE_ID` in `Secrets.xcconfig` to your own value (a bundle ID
   that is already registered by someone else will fail to sign).
   Your team comes from `DEVELOPMENT_TEAM` in `Secrets.xcconfig`; check it
   under **Signing & Capabilities** for the `Lyrics` and `LyricsWidget`
   targets.
3. Make sure Live Activities are enabled for the app in iOS Settings.
4. Run on a physical iPhone. Live Activities and background audio behave
   differently on Simulator, and CarPlay surfacing can only be confirmed on a
   real phone connected to the car.

## Lyrics display modes

Three toggle-able display modes in the app UI:

- **Original**: exactly what LRCLIB/Lyrics.ovh returns, no transform.
- **Transliterated**: same words, romanized into Latin script via Apple's
  on-device ICU transliterator. Free, offline, instant; no `GEMINI_API_KEY`
  needed. Meaning is unchanged, only the script.
- **Translated**: English meaning via the Gemini API, batched one request per
  song (not per line) and cached to disk so replaying a song doesn't spend more
  API quota. Requires `GEMINI_API_KEY`.

For a detected-English track, Transliterated and Translated are disabled
automatically (detected on-device with `NLLanguageRecognizer`, no network call)
since they would be near no-ops.

## Rebuilding the project

```bash
xcodegen generate
```

Run this after any change to `project.yml`, or after adding or removing Swift
files. XcodeGen picks up whole folders, so new files in `Lyrics/`,
`LyricsWidget/` or `Shared/` need no `project.yml` change.

## Running tests

Relay tests (no network, no Now Playing access):

```bash
python3 -m unittest discover -s mac-relay
```

`LyricsTests` covers everything that doesn't need a physical device or real
network access: gist reading, LRCLIB response parsing and synced-line lookup, the
LRCLIB-to-Lyrics.ovh fallback, Gemini request/response handling, ICU
transliteration, display modes, skipping songs, `TrackMatch` position math, and the on-disk localization cache.
Network clients take an injected `URLSession`, stubbed in tests via
`URLProtocolStub`, so no live calls are made and no API quota is spent.

```bash
xcodebuild -project Lyrics.xcodeproj -scheme Lyrics \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

Or Cmd+U in Xcode. Because `@testable import Lyrics` needs the test bundle to
host inside the app, `ContentView` skips starting the real sync engine and
keep-alive when `XCTestConfigurationFilePath` is set. Otherwise every test run
would poll the real gist and spend Gemini quota.

CI (`.github/workflows/ci.yml`) builds and runs the tests on every push to
`main` and on pull requests, using the placeholder values from
`Secrets.xcconfig.example`.

## Known limitations

- The Mac has to be on, awake and running the relay for lyrics to update.
- The relay uses `nowplaying-cli`, which relies on a private macOS API that
  Apple could change.
- Latency is bounded by the gist round trip: the relay write plus the phone's
  next poll.
- Whether the Live Activity appears on the CarPlay Dashboard depends on iOS,
  not on this app.
