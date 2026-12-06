#!/bin/bash
# Integration tests for scripts/fleet/fsrv.py (ephemeral port, temp dirs).
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 "$SCRIPT_DIR/fsrv_test.py"
