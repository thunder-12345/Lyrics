# Architecture

The [README](../README.md) covers setup. This page covers how the parts behave and why they are built this way.

## Data flow

```mermaid
sequenceDiagram
    participant Player as Music app (Mac)
    participant Relay as Mac relay
    participant Gist as Private gist
    participant App as iPhone app
    participant Lyrics as LRCLIB / Lyrics.ovh
    participant Car as Live Activity (CarPlay)

    loop every 0.25s
        Relay->>Player: read Now Playing
    end
    Relay->>Gist: write on track change, seek or pause
    loop every 1s, or 0.25s near the end of a song
        App->>Gist: read
    end
    App->>Lyrics: fetch once per song
    loop every 0.1s
        App->>App: pick the line for the current position
    end
    App->>Car: update when the line changes
```

## The timing model

The relay never streams a position. It publishes one reading, `elapsedSeconds` at `updatedAt`, and the phone works out the rest:

```
position now = elapsedSeconds + (now - updatedAt)
```

Steady playback therefore needs a single gist write per song. The relay runs the same formula to know what the phone believes, and writes again only when that is off by more than 0.4 seconds.

This relies on the Mac and iPhone clocks agreeing, which automatic network time takes care of. Delays the app can't see, such as Bluetooth buffering, are handled by the **Lyrics timing** control.

## Components

| Component | Responsibility |
|---|---|
| `nowplaying_relay.py` | `parse_reading` turns helper output into a `Reading`. `Relay` decides when to write. `gist_publisher` does the writing |
| `NowPlayingGistClient` | Fetches and decodes the gist. An empty track means nothing is playing |
| `LyricsSyncEngine` | Owns all playback state: current track, pause handling, polling speed, display mode |
| `LRCLIBClient` | Finds synced lyrics: exact match with duration, then a search across longer artist credits, then any recording |
| `LyricsOvhClient` | Plain, untimed lyrics when LRCLIB has none |
| `Transliterator` | On-device conversion to Latin script |
| `GeminiTranslationClient` | Translates a whole song in one request, with fallback models |
| `LyricsLocalizationCache` | Saves transliterations and translations to disk |
| `LiveActivityController` | Starts, updates and ends the Live Activity |
| `SilentAudioKeepAlive` | Keeps the app running in the background |

## Playback states

```mermaid
stateDiagram-v2
    [*] --> Paused
    Paused --> Playing: track received
    Playing --> Playing: new track, reset and fetch lyrics
    Playing --> Playing: newer exact position, re-anchor
    Playing --> Paused: nothing playing, freeze position
    Paused --> Playing: same track, resume from exact or frozen position
```

## Design decisions

**A gist instead of a server.** It is free, private, needs no hosting, and works when the Mac and phone are on different networks. The cost is a delay of up to about a second, and GitHub's limit of 5,000 requests an hour.

**Polling speed.** Reading once a second uses about 72% of that hourly limit. Polling speeds up to every 0.25 seconds only in a song's last 2 seconds, for at most 6 seconds, so the next song appears quickly without breaking the limit.

**Limits on writes.** Corrections are at least 2 seconds apart, or 15 seconds after five in one song. Without that, a source playing at 1.5x speed would look permanently wrong and use up the write limit.

**Pauses wait 5 seconds.** Short gaps between songs would otherwise flash "Paused" on the car display.

**Exact and inexact positions.** Some players report no timestamp, so their position is a guess. `positionIsExact` marks the difference, and a guess never overrides a position the app is already tracking.

**Late responses are dropped.** Lyrics and translations load in the background, and the listener may have skipped ahead by the time they arrive. Each result is checked against the current track before it is used.

**Translation is on demand.** Transliteration is free and runs for every non-English song. Translation uses Gemini quota, so it only runs when a mode that needs it is selected, and the result is cached.

## When something fails

| Failure | What happens |
|---|---|
| Gist write fails | The relay retries after 2 seconds |
| Gist read fails | The app shows an error, keeps its current position, and tries again on the next poll |
| No synced lyrics | Plain lyrics are shown without timing |
| No lyrics at all | The app says so and waits for the next song |
| Translation fails | The original lyrics stay on screen |
| Wrong or missing song length | Fast polling stops after 6 seconds, or never starts |
| Audio interrupted by a call or route change | The keep-alive restarts, at most every 5 seconds |

## Testing approach

The engine takes its clock and network clients as arguments. Tests move time by hand and serve canned responses, so they are repeatable and never touch real services. Live Activities, background audio and CarPlay can only be checked on a real iPhone.
