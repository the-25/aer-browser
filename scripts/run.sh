#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ ! -x "$AER_ROOT/build/aer.app/Contents/MacOS/aer" ]; then
    bash "$AER_ROOT/scripts/build.sh"
fi
open "$AER_ROOT/build/aer.app"
