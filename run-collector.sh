#!/usr/bin/env bash
# Launch the native C telemetry collector (auto-compiled once into a private
# 0700 XDG cache directory with symlink/hardlink/ownership/SHA-256 checks),
# falling back cleanly to collector.py on any compiler or verification failure.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$DIR/collector.c"
BASE_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}"
OMARCHY_CACHE="$BASE_CACHE/omarchy"
CACHE_DIR="$OMARCHY_CACHE/io.github.barryzzz.stats"

# Reject symlinks, non-directories, or directories not owned by the current user.
is_safe_dir() {
  local d="$1"
  [[ -n "$d" && ! -L "$d" && -d "$d" && -O "$d" ]]
}

# Reject symlinks, hardlinks (nlink != 1), non-regular files, wrong owner, or loose modes.
is_safe_file() {
  local f="$1" expected_mode="$2"
  [[ -n "$f" && ! -L "$f" && -f "$f" && -O "$f" ]] || return 1
  local info mode nlink
  info="$(stat -c '%a %h' "$f" 2>/dev/null)" || return 1
  read -r mode nlink <<<"$info"
  [[ "$mode" == "$expected_mode" && "$nlink" == "1" ]]
}

ensure_private_cache_dir() {
  umask 077
  if [[ ! -e "$BASE_CACHE" ]]; then
    mkdir -p "$BASE_CACHE" 2>/dev/null || return 1
  fi
  is_safe_dir "$BASE_CACHE" || return 1

  if [[ ! -e "$OMARCHY_CACHE" ]]; then
    mkdir "$OMARCHY_CACHE" 2>/dev/null || return 1
  fi
  is_safe_dir "$OMARCHY_CACHE" || return 1

  if [[ ! -e "$CACHE_DIR" ]]; then
    mkdir -m 700 "$CACHE_DIR" 2>/dev/null || return 1
  fi
  is_safe_dir "$CACHE_DIR" || return 1
  chmod 700 "$CACHE_DIR" 2>/dev/null || return 1
  [[ "$(stat -c '%a' "$CACHE_DIR" 2>/dev/null)" == "700" ]]
}

verify_cached_binary() {
  local bin="$1" stamp="$2" src_hash="$3"
  is_safe_file "$bin" "700" || return 1
  is_safe_file "$stamp" "600" || return 1
  local saved_src="" saved_bin="" actual_bin=""
  read -r saved_src saved_bin <"$stamp" 2>/dev/null || return 1
  [[ -n "$saved_src" && "$saved_src" == "$src_hash" ]] || return 1
  actual_bin="$(sha256sum "$bin" 2>/dev/null | awk '{print $1}')"
  [[ -n "$actual_bin" && "$actual_bin" == "$saved_bin" ]]
}

if [[ -f "$SRC" && ! -L "$SRC" ]]; then
  CC_BIN=""
  if command -v gcc >/dev/null 2>&1; then
    CC_BIN="gcc"
  elif command -v cc >/dev/null 2>&1; then
    CC_BIN="cc"
  elif command -v clang >/dev/null 2>&1; then
    CC_BIN="clang"
  fi

  if [[ -n "$CC_BIN" ]] && command -v sha256sum >/dev/null 2>&1 && ensure_private_cache_dir; then
    SRC_HASH="$(sha256sum "$SRC" 2>/dev/null | awk '{print $1}')"
    if [[ -n "$SRC_HASH" ]]; then
      BIN="$CACHE_DIR/stats-collector-${SRC_HASH:0:12}"
      STAMP="$BIN.sha256"

      if ! verify_cached_binary "$BIN" "$STAMP" "$SRC_HASH"; then
        rm -f -- "$BIN" "$STAMP" 2>/dev/null || true
        umask 077
        TMP_BIN="$(mktemp "$CACHE_DIR/.build.XXXXXX" 2>/dev/null || true)"
        TMP_STAMP="$(mktemp "$CACHE_DIR/.stamp.XXXXXX" 2>/dev/null || true)"
        if [[ -n "$TMP_BIN" && -n "$TMP_STAMP" ]]; then
          if "$CC_BIN" -O2 -Wall -Wno-unused-result "$SRC" -ldl -lm -o "$TMP_BIN" 2>/dev/null; then
            chmod 700 "$TMP_BIN" 2>/dev/null || true
            BIN_HASH="$(sha256sum "$TMP_BIN" 2>/dev/null | awk '{print $1}')"
            if [[ -n "$BIN_HASH" ]] && printf '%s %s\n' "$SRC_HASH" "$BIN_HASH" >"$TMP_STAMP"; then
              chmod 600 "$TMP_STAMP" 2>/dev/null || true
              mv -Tf -- "$TMP_BIN" "$BIN" 2>/dev/null || rm -f -- "$TMP_BIN"
              mv -Tf -- "$TMP_STAMP" "$STAMP" 2>/dev/null || rm -f -- "$TMP_STAMP"
            else
              rm -f -- "$TMP_BIN" "$TMP_STAMP"
            fi
          else
            rm -f -- "$TMP_BIN" "$TMP_STAMP"
          fi
        else
          rm -f -- "${TMP_BIN:-}" "${TMP_STAMP:-}" 2>/dev/null || true
        fi
      fi

      if verify_cached_binary "$BIN" "$STAMP" "$SRC_HASH"; then
        exec "$BIN" "$@"
      fi
    fi
  fi
fi

exec python3 "$DIR/collector.py" "$@"
