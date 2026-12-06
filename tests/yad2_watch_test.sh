#!/bin/bash
# Unit tests for scripts/yad2_ra_watch.py pure listing logic.
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 "$SCRIPT_DIR/yad2_watch_test.py"
