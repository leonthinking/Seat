#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/ModuleCache"
# Faster feedback is opt-in and cannot replace the no-argument full gate.
if [[ ${1:-} == --changed ]]; then
  shift
  if [[ -f scripts/internal_test_changes.py ]]; then
    exec python3 -B -m scripts.internal_test_changes "$@"
  fi
  exec python3 -B scripts/test_changes.py "$@"
fi
if [[ ${1:-} == --pre-merge && -f scripts/check_merge.py ]]; then
  shift
  exec python3 -B -m scripts.check_merge "$@"
fi
if (( $# )); then
  echo "Unknown test option: $1" >&2
  exit 2
fi
swift test --disable-sandbox
SEAT_CHECK_SWIFT_DISCOVERY=1 python3 -m unittest discover -s tests -v
# The internal checkout also carries the historical browser prototype.
if [[ -d prototype || -f tests/test_prototype_ui.cjs ]]; then
  node --test tests/test_prototype_model.cjs tests/test_prototype_ui.cjs
fi
python3 -m unittest discover -s scripts/integration -p 'test_*.py' -v
