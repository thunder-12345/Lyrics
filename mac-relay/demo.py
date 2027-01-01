"""Simulates a listening session and prints what the relay would publish.

    python3 mac-relay/demo.py

Runs the real Relay logic against a scripted player, so it needs no Mac, gist,
token or nowplaying-cli. Simulated time, so it finishes instantly.
"""
from nowplaying_relay import LOOP_INTERVAL, Reading, Relay, gist_content

# (start second, what happens, track or None if paused, position at that moment)
SESSION = [
    (0, "First Song starts", "First Song", 0),
    (30, "listener seeks ahead to 1:30", "First Song", 90),
    (45, "paused for 2 seconds (too short to show as paused)", None, None),
    (47, "resumed", "First Song", 105),
    (60, "skipped to Second Song", "Second Song", 0),
    (80, "paused", None, None),
    (100, "resumed", "Second Song", 20),
]
SESSION_SECONDS = 120
START = 1_800_000_000  # an arbitrary date, so the output never changes


def reading_at(second):
    started, _, track, position = [event for event in SESSION if event[0] <= second][-1]
    if track is None:
        return None
    return Reading(track, "Demo Artist", position + second - started, START + second, 180.0, True)


def run(show=print):
    """Plays the session and returns the published (second, reason, content) list."""
    writes = []
    second = 0.0

    def publish(reading, reason):
        # A real pause is stamped with the current time; keep the demo repeatable.
        content = gist_content(reading) if reading else {"track": "", "artist": "", "elapsedSeconds": 0}
        writes.append((second, reason, content))
        label = f'{content["track"]} at {content["elapsedSeconds"]:.0f}s' if reading else "nothing playing"
        show(f"{second:7.2f}s    -> gist write ({reason}): {label}")
        return True

    relay = Relay(publish)
    events = {event[0]: event[1] for event in SESSION}
    steps = int(SESSION_SECONDS / LOOP_INTERVAL)
    for step in range(steps):
        second = step * LOOP_INTERVAL
        if second in events:
            show(f"{second:7.2f}s  {events[second]}")
        relay.step(reading_at(second), START + second)
    show(f"\n{steps} checks of the player, {len(writes)} gist writes")
    return writes


if __name__ == "__main__":
    run()
