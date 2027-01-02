#!/usr/bin/env bash
# See README.md for the required receipt and payout limits.
set -euo pipefail
exec python3 -I -B "$(dirname "$0")/payout.py" "$@"
