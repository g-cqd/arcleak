#!/bin/bash
# Determinism gate (analyzerkit ADR-0034): same inputs must produce byte-identical
# output across repeated runs and across shuffled input file orders, for both
# `arcleak analyze` and `arcleak obligations`.
set -euo pipefail
cd "$(dirname "$0")/.."

BIN="${1:-$(swift build --show-bin-path)/arcleak}"
TARGET="${2:-Sources}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

run_cmd() {
  local sub="$1"; local out="$2"; shift 2
  local status=0
  "$BIN" "$sub" "$@" --format json --no-cache --relative-to . > "$out" 2> "$TMP/stderr" || status=$?
  if [ "$status" -ne 0 ] && [ "$status" -ne 1 ]; then
    echo "FAIL: arcleak $sub exited $status:" >&2
    cat "$TMP/stderr" >&2
    exit "$status"
  fi
}

FILES=()
while IFS= read -r f; do
  FILES+=("$f")
done < <(find "$TARGET" -name '*.swift' -type f | python3 -c '
import random, sys
lines = [l.rstrip("\n") for l in sys.stdin if l.strip()]
random.Random(42).shuffle(lines)
print("\n".join(lines))
')

for sub in analyze obligations; do
  run_cmd "$sub" "$TMP/${sub}-1.json" "$TARGET"
  run_cmd "$sub" "$TMP/${sub}-2.json" "$TARGET"
  if ! cmp -s "$TMP/${sub}-1.json" "$TMP/${sub}-2.json"; then
    echo "FAIL: arcleak $sub output differs between two consecutive runs" >&2
    diff -u "$TMP/${sub}-1.json" "$TMP/${sub}-2.json" | head -40 >&2
    exit 1
  fi
  if [ "${#FILES[@]}" -gt 1 ]; then
    run_cmd "$sub" "$TMP/${sub}-3.json" "${FILES[@]}"
    if ! cmp -s "$TMP/${sub}-1.json" "$TMP/${sub}-3.json"; then
      echo "FAIL: arcleak $sub output differs when input file order is shuffled" >&2
      diff -u "$TMP/${sub}-1.json" "$TMP/${sub}-3.json" | head -40 >&2
      exit 1
    fi
  fi
  echo "determinism: arcleak $sub is byte-identical across repeated and shuffled runs (${#FILES[@]} files)"
done
