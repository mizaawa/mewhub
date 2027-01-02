#!/usr/bin/env bash
set -u

SOURCE="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || readlink -f "$0")"
SCRIPT_DIR="$(cd "$(dirname "$SOURCE")" && pwd)"
BUNDLE_DIR="${SCRIPT_DIR}/bundle"
BIN="${BUNDLE_DIR}/mewhub"

REQUESTED_BACKEND=""
REQUESTED_IMPELLER=""
ARGS=()
for arg in "$@"; do
  case "$arg" in
    --x11)
      REQUESTED_BACKEND="x11"
      ;;
    --wayland)
      REQUESTED_BACKEND="wayland"
      ;;
    --impeller)
      REQUESTED_IMPELLER="1"
      ;;
    --no-impeller|--skia)
      REQUESTED_IMPELLER="0"
      ;;
    *)
      ARGS+=("$arg")
      ;;
  esac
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

# Detect KDE Plasma desktop so we can keep native KWin server-side decorations
# (SSD) instead of GTK3 software-composited client-side shadow borders.
DESKTOP_HINTS="${XDG_CURRENT_DESKTOP:-}:${DESKTOP_SESSION:-}"
DESKTOP_HINTS_LOWER="$(printf '%s' "$DESKTOP_HINTS" | tr '[:upper:]' '[:lower:]')"
IS_KDE_PLASMA=0
if [ -n "${KDE_FULL_SESSION:-}" ] || [ -n "${KDE_SESSION_VERSION:-}" ]; then
  IS_KDE_PLASMA=1
else
  case "$DESKTOP_HINTS_LOWER" in
    *kde*|*plasma*) IS_KDE_PLASMA=1 ;;
  esac
fi

if [ "$IS_KDE_PLASMA" -eq 1 ] && [ -z "${GTK_CSD:-}" ]; then
  export GTK_CSD=0
fi

# Allow explicit renderer selection via CLI flag or MEWHUB_LINUX_IMPELLER.
if [ -n "$REQUESTED_IMPELLER" ]; then
  export MEWHUB_LINUX_IMPELLER="$REQUESTED_IMPELLER"
fi

# Resolve display backend priority:
#   1. CLI flag (--x11 / --wayland)
#   2. MEWHUB_LINUX_BACKEND / MEWHUB_GDK_BACKEND (unless set to "auto")
#   3. Existing GDK_BACKEND
#   4. Native session default (preserves Wayland crispness & HiDPI)
ENV_BACKEND="${MEWHUB_LINUX_BACKEND:-${MEWHUB_GDK_BACKEND:-}}"
ENV_BACKEND_LOWER="$(printf '%s' "$ENV_BACKEND" | tr '[:upper:]' '[:lower:]')"
if [ -n "$REQUESTED_BACKEND" ]; then
  export GDK_BACKEND="$REQUESTED_BACKEND"
elif [ -n "$ENV_BACKEND" ] && [ "$ENV_BACKEND_LOWER" != "auto" ]; then
  export GDK_BACKEND="$ENV_BACKEND"
fi

# Under Wayland, Flutter's FlView/GtkGLArea + GTK3 GdkFrameClock already
# synchronize presentation to wl_surface_frame callbacks. Leaving Mesa/NVIDIA
# OpenGL swap-interval vsync enabled causes a second blocking vblank wait that
# halves frame rate on KDE Plasma Wayland. Respect user overrides and
# MEWHUB_LINUX_VSYNC=1, and skip when forcing X11 or running on pure X11.
SESSION_TYPE_LOWER="$(printf '%s' "${XDG_SESSION_TYPE:-}" | tr '[:upper:]' '[:lower:]')"
EFFECTIVE_BACKEND_LOWER="$(printf '%s' "${GDK_BACKEND:-}" | tr '[:upper:]' '[:lower:]')"
EFFECTIVE_BACKEND_FIRST="${EFFECTIVE_BACKEND_LOWER%%,*}"
EFFECTIVE_BACKEND_FIRST="${EFFECTIVE_BACKEND_FIRST#"${EFFECTIVE_BACKEND_FIRST%%[![:space:]]*}"}"
EFFECTIVE_BACKEND_FIRST="${EFFECTIVE_BACKEND_FIRST%"${EFFECTIVE_BACKEND_FIRST##*[![:space:]]}"}"
VSYNC_OVERRIDE_LOWER="$(printf '%s' "${MEWHUB_LINUX_VSYNC:-}" | tr '[:upper:]' '[:lower:]')"
IS_WAYLAND_SESSION=0
if [ -n "${WAYLAND_DISPLAY:-}" ] || [[ "$SESSION_TYPE_LOWER" == *wayland* ]]; then
  IS_WAYLAND_SESSION=1
fi
VSYNC_REQUESTED=0
case "$VSYNC_OVERRIDE_LOWER" in
  1|true|yes|on) VSYNC_REQUESTED=1 ;;
esac
SET_WAYLAND_VBLANK_MODE=0
SET_WAYLAND_GL_SYNC=0
if [ "$IS_WAYLAND_SESSION" -eq 1 ] && [ "$EFFECTIVE_BACKEND_FIRST" != "x11" ] && [ "$VSYNC_REQUESTED" -eq 0 ]; then
  if [ -z "${vblank_mode:-}" ]; then
    export vblank_mode=0
    SET_WAYLAND_VBLANK_MODE=1
  fi
  if [ -z "${__GL_SYNC_TO_VBLANK:-}" ]; then
    export __GL_SYNC_TO_VBLANK=0
    SET_WAYLAND_GL_SYNC=1
  fi
fi

# Under Wayland (when no explicit backend override was requested), launch
# natively and fall back once to XWayland if the process crashes immediately
# with SIGABRT (134) or SIGSEGV (139) and an XWayland DISPLAY is available.
if [ -n "${WAYLAND_DISPLAY:-}" ] && [ -z "${GDK_BACKEND:-}" ]; then
  SECONDS=0
  "$BIN" ${ARGS[@]+"${ARGS[@]}"}
  STATUS=$?
  if [ "$SECONDS" -lt 3 ] && { [ "$STATUS" -eq 134 ] || [ "$STATUS" -eq 139 ]; } && [ -n "${DISPLAY:-}" ]; then
    echo "Warning: MewHub exited with status $STATUS under Wayland within ${SECONDS}s; retrying once with GDK_BACKEND=x11." >&2
    if [ "$SET_WAYLAND_VBLANK_MODE" -eq 1 ]; then
      unset vblank_mode
    fi
    if [ "$SET_WAYLAND_GL_SYNC" -eq 1 ]; then
      unset __GL_SYNC_TO_VBLANK
    fi
    GDK_BACKEND=x11 exec "$BIN" ${ARGS[@]+"${ARGS[@]}"}
  fi
  exit "$STATUS"
fi

exec "$BIN" ${ARGS[@]+"${ARGS[@]}"}
