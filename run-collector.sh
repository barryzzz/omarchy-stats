#!/usr/bin/env bash
# Launch the native C telemetry collector (auto-compiled once into XDG cache),
# falling back cleanly to collector.py if no C compiler is available.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$DIR/collector.c"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/omarchy"

if [[ -f "$SRC" ]]; then
  CC_BIN=""
  if command -v gcc >/dev/null 2>&1; then
    CC_BIN="gcc"
  elif command -v cc >/dev/null 2>&1; then
    CC_BIN="cc"
  elif command -v clang >/dev/null 2>&1; then
    CC_BIN="clang"
  fi

  if [[ -n "$CC_BIN" ]]; then
    HASH="$(sha256sum "$SRC" 2>/dev/null | cut -c1-12)"
    BIN="$CACHE_DIR/stats-collector-${HASH:-v1}"
    if [[ ! -x "$BIN" ]]; then
      mkdir -p "$CACHE_DIR" 2>/dev/null || true
      TMP="$BIN.tmp.$$"
      if "$CC_BIN" -O2 -Wall -Wno-unused-result "$SRC" -ldl -lm -o "$TMP" 2>/dev/null; then
        mv -f "$TMP" "$BIN" 2>/dev/null || rm -f "$TMP"
      else
        rm -f "$TMP"
      fi
    fi
    if [[ -x "$BIN" ]]; then
      exec "$BIN" "$@"
    fi
  fi
fi

exec python3 "$DIR/collector.py" "$@"
