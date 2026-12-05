#!/usr/bin/env bash
# Clean shutdown (before power-off / rebooting into the other OS).
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

load_env
cd "$STACK_DIR"
docker compose down
echo "Stack stopped."
