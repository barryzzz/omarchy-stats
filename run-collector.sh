#!/usr/bin/env bash
# Launch the native C telemetry collector (auto-compiled once into a private
# 0700 cache directory with strict non-writable-ancestor verification and
# TOCTOU-free /proc/self/fd execution), falling back cleanly to collector.py
# on any compiler, path-safety, or integrity verification failure.
set -uo pipefail
shopt -s execfail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$DIR/collector.c"
MY_UID="$(id -u)"

BASE_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}"
# Normalize trailing slashes without resolving symlinks.
while [[ "$BASE_CACHE" == */ && "$BASE_CACHE" != "/" ]]; do
  BASE_CACHE="${BASE_CACHE%/}"
done
OMARCHY_CACHE="$BASE_CACHE/omarchy"
CACHE_DIR="$OMARCHY_CACHE/io.github.barryzzz.stats"

# Verify a single existing directory has no symlink, is owned by root or MY_UID,
# and has neither group-write (0020) nor world-write (0002) permission bits.
is_safe_ancestor() {
  local d="$1"
  [[ -n "$d" && ! -L "$d" && -d "$d" ]] || return 1
  local uid mode
  read -r uid mode < <(stat -c '%u %a' "$d" 2>/dev/null) || return 1
  [[ "$uid" == "0" || "$uid" == "$MY_UID" ]] || return 1
  (( (8#$mode & 8#0022) == 0 ))
}

# Verify every ancestor component from / down to the given path (inclusive)
# is safe and non-writable by other users. Rejects relative paths and ".." segments.
verify_ancestor_chain() {
  local target="$1"
  [[ "$target" == /* && "$target" != "/" ]] || return 1
  is_safe_ancestor "/" || return 1
  local cur="" part
  local -a parts=()
  IFS='/' read -ra parts <<<"${target#/}"
  for part in "${parts[@]}"; do
    [[ -n "$part" && "$part" != "." && "$part" != ".." ]] || return 1
    cur="$cur/$part"
    is_safe_ancestor "$cur" || return 1
  done
  return 0
}

# Verify a leaf directory owned strictly by MY_UID with non-writable bits.
is_owned_private_dir() {
  local d="$1"
  [[ -n "$d" && ! -L "$d" && -d "$d" && -O "$d" ]] || return 1
  local uid mode
  read -r uid mode < <(stat -c '%u %a' "$d" 2>/dev/null) || return 1
  [[ "$uid" == "$MY_UID" ]] && (( (8#$mode & 8#0022) == 0 ))
}

ensure_private_cache_dir() {
  umask 077
  [[ "$BASE_CACHE" == /* && "$BASE_CACHE" != "/" ]] || return 1
  [[ "$BASE_CACHE" != *"/../"* && "$BASE_CACHE" != *"/.." && "$BASE_CACHE" != *"/./"* && "$BASE_CACHE" != *"/." ]] || return 1

  # Reject if any existing parent of BASE_CACHE (or BASE_CACHE itself) is writable
  # by non-owners (e.g. /tmp or a shared group-writable cache directory).
  local parent="$BASE_CACHE"
  while [[ ! -e "$parent" && "$parent" != "/" ]]; do
    parent="${parent%/*}"
    [[ -n "$parent" ]] || parent="/"
  done
  verify_ancestor_chain "$parent" || return 1

  if [[ ! -e "$BASE_CACHE" ]]; then
    mkdir -p "$BASE_CACHE" 2>/dev/null || return 1
  fi
  verify_ancestor_chain "$BASE_CACHE" || return 1
  is_owned_private_dir "$BASE_CACHE" || return 1

  if [[ ! -e "$OMARCHY_CACHE" ]]; then
    mkdir -m 700 "$OMARCHY_CACHE" 2>/dev/null || return 1
  fi
  is_owned_private_dir "$OMARCHY_CACHE" || return 1

  if [[ ! -e "$CACHE_DIR" ]]; then
    mkdir -m 700 "$CACHE_DIR" 2>/dev/null || return 1
  fi
  is_owned_private_dir "$CACHE_DIR" || return 1
  chmod 700 "$CACHE_DIR" 2>/dev/null || return 1
  [[ "$(stat -c '%a' "$CACHE_DIR" 2>/dev/null)" == "700" ]] || return 1
  verify_ancestor_chain "$CACHE_DIR"
}

is_safe_regular_file() {
  local f="$1" expected_mode="$2"
  [[ -n "$f" && ! -L "$f" && -f "$f" && -O "$f" ]] || return 1
  local uid mode nlink
  read -r uid mode nlink < <(stat -c '%u %a %h' "$f" 2>/dev/null) || return 1
  [[ "$uid" == "$MY_UID" && "$mode" == "$expected_mode" && "$nlink" == "1" ]]
}

# Pin the cached binary to an open file descriptor, verify its pinned inode
# metadata + SHA-256 against the verified stamp, and exec that exact FD via
# /proc/self/fd/<fd> so no second path lookup occurs after verification.
exec_verified_binary() {
  local bin="$1" stamp="$2" src_hash="$3"
  shift 3

  verify_ancestor_chain "$CACHE_DIR" || return 1
  is_safe_regular_file "$stamp" "600" || return 1
  is_safe_regular_file "$bin" "700" || return 1

  local saved_src="" saved_bin=""
  read -r saved_src saved_bin <"$stamp" 2>/dev/null || return 1
  [[ -n "$saved_src" && "$saved_src" == "$src_hash" && -n "$saved_bin" ]] || return 1

  local bin_fd
  exec {bin_fd}<"$bin" 2>/dev/null || return 1

  local ftype uid mode nlink actual_bin
  read -r uid mode nlink ftype < <(stat -Lc '%u %a %h %F' "/proc/self/fd/$bin_fd" 2>/dev/null) || {
    exec {bin_fd}<&-
    return 1
  }
  if [[ "$ftype" != "regular file" || "$uid" != "$MY_UID" || "$mode" != "700" || "$nlink" != "1" ]]; then
    exec {bin_fd}<&-
    return 1
  fi

  actual_bin="$(sha256sum "/proc/self/fd/$bin_fd" 2>/dev/null | awk '{print $1}')"
  if [[ -z "$actual_bin" || "$actual_bin" != "$saved_bin" ]]; then
    exec {bin_fd}<&-
    return 1
  fi

  exec "/proc/self/fd/$bin_fd" "$@"
  exec {bin_fd}<&-
  return 1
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

      # Fast path: execute already-verified cached binary via pinned FD.
      exec_verified_binary "$BIN" "$STAMP" "$SRC_HASH" "$@" || true

      # Cache miss or verification failure: rebuild cleanly inside private 0700 dir.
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

      exec_verified_binary "$BIN" "$STAMP" "$SRC_HASH" "$@" || true
    fi
  fi
fi

exec python3 "$DIR/collector.py" "$@"
