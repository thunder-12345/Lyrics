import json
import unittest
from datetime import datetime

from nowplaying_relay import Reading, Relay, gist_content, parse_reading


def info(**overrides):
    return {"title": "Song", "artist": "Artist", "playbackRate": 1,
            "elapsedTimeMicros": 10_000_000, "timestampEpochMicros": 1_000_000_000,
            "durationMicros": 200_000_000, **overrides}


def playing(position, at, track="Song", exact=True):
    return Reading(track, "Artist", position, at, 200, exact)


class ParseTests(unittest.TestCase):
    def test_brings_an_old_reading_up_to_now(self):
        reading = parse_reading(info(), now=1030.5)
        self.assertAlmostEqual(reading.position, 40.5)
        self.assertTrue(reading.exact)

    def test_missing_timestamp_is_flagged_inexact(self):
        self.assertFalse(parse_reading(info(timestampEpochMicros=None), now=1030).exact)

    def test_paused_or_incomplete_info_is_not_playing(self):
        for bad in (None, info(playbackRate=0), info(playbackRate=None), info(title=None), info(artist="")):
            self.assertIsNone(parse_reading(bad, now=1000))

    def test_missing_duration_is_null_not_zero(self):
        self.assertIsNone(parse_reading(info(durationMicros=None), now=1000).duration)


class ContentTests(unittest.TestCase):
    def test_whole_second_timestamp_does_not_lose_precision(self):
        content = json.loads(json.dumps(gist_content(playing(40.0, at=1000.9))))
        updated = datetime.strptime(content["updatedAt"] + "+0000", "%Y-%m-%dT%H:%M:%SZ%z").timestamp()
        self.assertAlmostEqual(content["elapsedSeconds"] + (1005.9 - updated), 45.0)


class RelayTests(unittest.TestCase):
    def setUp(self):
        self.writes = []
        self.ok = True
        self.relay = Relay(self.publish)

    def publish(self, reading, reason):
        self.writes.append((reason, reading))
        return self.ok

    def reasons(self):
        return [reason for reason, _ in self.writes]

    def test_steady_playback_writes_once(self):
        for i in range(400):
            t = i * 0.25
            self.relay.step(playing(5 + t, at=t), t)
        self.assertEqual(self.reasons(), ["start"])

    def test_seek_is_corrected(self):
        self.relay.step(playing(5, at=0), 0)
        self.relay.step(playing(65, at=10), 10)
        self.assertEqual(self.reasons(), ["start", "drift"])

    def test_short_pause_is_corrected_on_resume(self):
        self.relay.step(playing(5, at=0), 0)
        self.relay.step(None, 10)
        self.relay.step(None, 12)
        self.relay.step(playing(15, at=13), 13)
        self.assertEqual(self.reasons(), ["start", "drift"])

    def test_sustained_pause_is_published_once(self):
        self.relay.step(playing(5, at=0), 0)
        for t in range(10, 30):
            self.relay.step(None, t)
        self.assertEqual(self.reasons(), ["start", "state"])

    def test_track_change_is_immediate_and_stale_position_then_fixed(self):
        self.relay.step(playing(195, at=0), 0)
        self.relay.step(playing(195.5, at=0.5, track="Next"), 0.5)
        self.relay.step(playing(0.5, at=1, track="Next"), 1)
        self.relay.step(playing(2, at=2.5, track="Next"), 2.5)
        self.assertEqual(self.reasons(), ["start", "state", "drift"])

    def test_failed_write_is_retried_after_a_gap(self):
        self.ok = False
        self.relay.step(playing(5, at=0), 0)
        self.ok = True
        self.relay.step(playing(6, at=1), 1)
        self.relay.step(playing(7, at=2), 2)
        self.assertEqual(self.reasons(), ["start", "start"])

    def test_constant_drift_cannot_flood_github(self):
        for i in range(4 * 3600):
            t = i * 0.25
            self.relay.step(playing(t * 1.5, at=t), t)
        self.assertLess(len(self.writes), 300)

    def test_inexact_positions_never_trigger_corrections(self):
        self.relay.step(playing(0, at=0, exact=False), 0)
        self.relay.step(playing(0, at=60, exact=False), 60)
        self.assertEqual(self.reasons(), ["start"])


if __name__ == "__main__":
    unittest.main()
