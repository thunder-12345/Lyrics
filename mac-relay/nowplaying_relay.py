"""Relays macOS Now Playing info to a private gist that the iOS app polls.

Accurate timing depends on publishing a real playback position together with
the moment it was true. `nowplaying-cli get elapsedTime` can't provide that:
on recent macOS it drops the reading's timestamp and prints 0. The helper
library it ships with does return both, so this calls the helper directly.

The phone extrapolates from the last published position, so the gist is only
written when the track or play state changes, or when that extrapolation has
become wrong (a seek, a short pause, buffering).

Standard library only, and Python 3.9 compatible (macOS's /usr/bin/python3).
"""
import json
import math
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Optional

LOG_FILE = "/tmp/lyrics_nowplaying_timing.log"
LOOP_INTERVAL = 0.25
# A momentary blip shouldn't flash "Paused" on CarPlay; only a pause
# sustained this long counts.
PAUSE_CONFIRM_SECONDS = 5.0
# How wrong the phone's position may get before it's worth a gist write.
DRIFT_THRESHOLD = 0.4
# Spacing for corrections and retries. The longer gap applies once a track has
# needed several, so odd sources (e.g. 1.5x video) can't exhaust GitHub's
# hourly write limit.
WRITE_GAP = 2.0
SLOW_WRITE_GAP = 15.0
FAST_CORRECTIONS_PER_TRACK = 5


@dataclass(frozen=True)
class Reading:
    track: str
    artist: str
    position: float  # seconds into the track at `at`
    at: float  # unix time
    duration: Optional[float]
    exact: bool  # False if the player gave no timestamp for its position

    @property
    def key(self):
        return (self.track, self.artist)


def parse_reading(info, now):
    """Turns the helper's JSON into a Reading, or None if nothing is playing."""
    if not info:
        return None
    track, artist = info.get("title") or "", info.get("artist") or ""
    # A paused Spotify Connect session omits playbackRate instead of sending 0.
    rate = info.get("playbackRate") or 0
    if not track or not artist or rate <= 0:
        return None

    position = (info.get("elapsedTimeMicros") or 0) / 1e6
    timestamp = info.get("timestampEpochMicros")
    exact = timestamp is not None and info.get("elapsedTimeMicros") is not None
    if exact:
        # The player reports its position only occasionally; bring it up to now.
        position += (now - timestamp / 1e6) * rate
    duration = (info.get("durationMicros") or 0) / 1e6
    return Reading(track, artist, position, now, duration or None, exact)


def gist_content(reading):
    if reading is None:
        return {"track": "", "artist": "", "elapsedSeconds": 0,
                "updatedAt": iso(time.time()), "duration": None}
    # The app parses updatedAt as whole seconds, so publish the position as of
    # the whole second rather than rounding the time and losing up to 1s.
    second = math.floor(reading.at)
    return {
        "track": reading.track,
        "artist": reading.artist,
        "elapsedSeconds": round(reading.position - (reading.at - second), 3),
        "updatedAt": iso(second),
        "duration": reading.duration,
        "positionIsExact": reading.exact,
    }


def iso(timestamp):
    return datetime.fromtimestamp(int(timestamp), timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Relay:
    """Decides when the gist needs writing. `publish` returns True on success."""

    def __init__(self, publish):
        self.publish = publish
        self.has_published = False
        self.published = None  # last Reading written; None means "paused"
        self.not_playing_since = None
        self.last_attempt = -math.inf
        self.last_failed = False
        self.corrections = 0

    def step(self, reading, now):
        if reading is None:
            if self.not_playing_since is None:
                self.not_playing_since = now
            if now - self.not_playing_since < PAUSE_CONFIRM_SECONDS:
                return
        else:
            self.not_playing_since = None

        reason = self.reason_to_write(reading, now)
        if reason is None:
            return
        self.last_attempt = now
        self.last_failed = not self.publish(reading, reason)
        if self.last_failed:
            return
        self.corrections = self.corrections + 1 if reason == "drift" else 0
        self.has_published = True
        self.published = reading

    def reason_to_write(self, reading, now):
        since_attempt = now - self.last_attempt
        if self.last_failed and since_attempt < WRITE_GAP:
            return None
        if not self.has_published:
            return "start"
        old = self.published
        if (reading and reading.key) != (old and old.key):
            return "state"
        if reading is None or not reading.exact:
            return None
        gap = WRITE_GAP if self.corrections < FAST_CORRECTIONS_PER_TRACK else SLOW_WRITE_GAP
        phone_position = old.position + (reading.at - old.at)
        if since_attempt >= gap and abs(reading.position - phone_position) > DRIFT_THRESHOLD:
            return "drift"
        return None


def log(message):
    with open(LOG_FILE, "a") as f:
        f.write(f"[LyricsTiming] {iso(time.time())} {message}\n")


def helper_command():
    cli = shutil.which("nowplaying-cli")
    if not cli:
        sys.exit("nowplaying-cli not found. Install it with: brew install nowplaying-cli")
    prefix = os.path.dirname(os.path.dirname(os.path.realpath(cli)))
    script = os.path.join(prefix, "share/nowplaying-cli/scripts/mediaremote-mini.pl")
    library = os.path.join(prefix, "lib/nowplaying-cli/MediaRemoteMini.dylib")
    for path in (script, library):
        if not os.path.exists(path):
            sys.exit(f"Missing {path}. Run: brew upgrade nowplaying-cli")
    # Only Apple-signed binaries such as /usr/bin/perl may read Now Playing.
    return ["/usr/bin/perl", script, library, "adapter_get_env"]


def read_now_playing(command):
    env = {**os.environ, "MEDIAREMOTEADAPTER_OPTION_micros": "1"}
    try:
        out = subprocess.run(command, env=env, capture_output=True, timeout=5).stdout
        info = json.loads(out)
    except (subprocess.TimeoutExpired, ValueError):
        return None
    return parse_reading(info, time.time())


def gist_publisher(gist_id, token):
    def publish(reading, reason):
        content = gist_content(reading)
        body = {"files": {"nowplaying.json": {"content": json.dumps(content)}}}
        request = urllib.request.Request(
            f"https://api.github.com/gists/{gist_id}",
            data=json.dumps(body).encode(),
            method="PATCH",
            headers={
                "Authorization": f"token {token}",
                "Accept": "application/vnd.github+json",
                "User-Agent": "lyrics-relay",
            },
        )
        started = time.time()
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                status = response.status
                response.read()
        except urllib.error.HTTPError as error:
            status = error.code
        except OSError as error:
            status = repr(error)
        log(f'relay_publish reason={reason} status="{status}" '
            f'write_ms={int((time.time() - started) * 1000)} '
            f'elapsed={content["elapsedSeconds"]} exact={content.get("positionIsExact")} '
            f'track="{content["track"]}" artist="{content["artist"]}"')
        return status == 200
    return publish


def main():
    try:
        gist_id, token = os.environ["NOW_PLAYING_GIST_ID"], os.environ["GITHUB_TOKEN"]
    except KeyError as missing:
        sys.exit(f"Set {missing} before running the relay")
    command = helper_command()
    relay = Relay(gist_publisher(gist_id, token))
    while True:
        relay.step(read_now_playing(command), time.time())
        time.sleep(LOOP_INTERVAL)


if __name__ == "__main__":
    main()
