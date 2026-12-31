#!/usr/bin/env bash
set -u

SOURCE="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || readlink -f "$0")"
SCRIPT_DIR="$(cd "$(dirname "$SOURCE")" && pwd)"
BUNDLE_DIR="${SCRIPT_DIR}/bundle"
BIN="${BUNDLE_DIR}/mewhub"

FORCE_X11=0
ARGS=()
for arg in "$@"; do
  if [ "$arg" = "--x11" ]; then
    FORCE_X11=1
  else
    ARGS+=("$arg")
  fi
done

if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
  echo "MewHub Desktop requires an active X11 or Wayland graphical session (DISPLAY / WAYLAND_DISPLAY is unset). For headless servers, use install-work.sh instead." >&2
  exit 1
fi

if [ ! -x "$BIN" ]; then
  echo "MewHub binary not found or not executable: $BIN" >&2
  exit 1
fi

if [ -d "${BUNDLE_DIR}/lib" ]; then
  export LD_LIBRARY_PATH="${BUNDLE_DIR}/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

if [ "$FORCE_X11" -eq 1 ]; then
  export GDK_BACKEND="x11"
elif [ -n "${MEWHUB_GDK_BACKEND:-}" ]; then
  export GDK_BACKEND="${MEWHUB_GDK_BACKEND}"
fi

if [ -n "${WAYLAND_DISPLAY:-}" ] && [ -z "${GDK_BACKEND:-}" ]; then
  SECONDS=0
  "$BIN" ${ARGS[@]+"${ARGS[@]}"}
  STATUS=$?
  if [ "$SECONDS" -lt 3 ] && { [ "$STATUS" -eq 134 ] || [ "$STATUS" -eq 139 ]; }; then
    echo "Warning: MewHub exited with status $STATUS under Wayland within ${SECONDS}s; retrying once with GDK_BACKEND=x11." >&2
    GDK_BACKEND=x11 exec "$BIN" ${ARGS[@]+"${ARGS[@]}"}
  fi
  exit "$STATUS"
fi

exec "$BIN" ${ARGS[@]+"${ARGS[@]}"}
