#!/bin/bash
# Entry point for launchd; the relay itself is nowplaying_relay.py.
#
# Runs as one long-lived loop (launchd KeepAlive, not StartInterval) because
# macOS coalesces/delays StartInterval firings to save power, which made new
# songs slow to pick up.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
exec /usr/bin/python3 "$(dirname "$0")/nowplaying_relay.py"
