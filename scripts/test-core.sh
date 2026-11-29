#!/usr/bin/env bash
# Runs ReyDLCore unit + engine tests (engine tests start scripts/range_server.py on 127.0.0.1).
set -euo pipefail
cd "$(dirname "$0")/../Packages/ReyDLCore"
NO_PROXY=127.0.0.1,localhost no_proxy=127.0.0.1,localhost swift test "$@"
