#!/bin/bash
# Contract tests for scripts/tools/captcha_solver.py.
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 "$SCRIPT_DIR/captcha_solver_test.py"
