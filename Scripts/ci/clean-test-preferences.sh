#!/bin/bash
# Deletes the preference files the tests leave behind (one per test suite name, with a UUID). Never Localia's own.
set -euo pipefail
U='[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}'
find -E "$HOME/Library/Preferences" -maxdepth 1 -type f \
  -regex ".*/(fr\.vincentlauriat\.localia\.tests\.|localia\.test\.|localia\.test\.firstrun\.|localia-engine-settings-|localia-test-)$U\.plist" \
  -print -delete | wc -l | xargs echo "test preference files deleted:"
