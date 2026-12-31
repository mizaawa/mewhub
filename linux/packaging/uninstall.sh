#!/usr/bin/env bash
set -euo pipefail

MODE="auto"
while [ $# -gt 0 ]; do
  case "$1" in
    --system)
      MODE="system"
      ;;
    --user)
      MODE="user"
      ;;
    -h|--help)
      echo "Usage: ./uninstall.sh [--user | --system]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
  shift
done

if [ "$MODE" = "auto" ]; then
  if [ "$(id -u)" -eq 0 ]; then
    MODE="system"
  else
    MODE="user"
  fi
fi

SUDO=""
if [ "$MODE" = "system" ]; then
  INSTALL_DIR="/opt/mewhub-client"
  BIN_LINK="/usr/local/bin/mewhub"
  DESKTOP_DIR="/usr/share/applications"
  ICON_ROOT="/usr/share/icons/hicolor"
  ICON_FILE="${ICON_ROOT}/256x256/apps/mewhub.png"
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
      SUDO="sudo"
    else
      echo "Error: --system requires root privileges or sudo." >&2
      exit 1
    fi
  fi
else
  INSTALL_DIR="${HOME}/.local/share/mewhub-desktop"
  BIN_LINK="${HOME}/.local/bin/mewhub"
  DESKTOP_DIR="${HOME}/.local/share/applications"
  ICON_ROOT="${HOME}/.local/share/icons/hicolor"
  ICON_FILE="${ICON_ROOT}/256x256/apps/mewhub.png"
fi

${SUDO:+$SUDO} rm -rf "$INSTALL_DIR"
${SUDO:+$SUDO} rm -f "$BIN_LINK" "${DESKTOP_DIR}/mewhub.desktop" "$ICON_FILE"

if command -v update-desktop-database >/dev/null 2>&1; then
  ${SUDO:+$SUDO} update-desktop-database "$DESKTOP_DIR" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  ${SUDO:+$SUDO} gtk-update-icon-cache -f -t "$ICON_ROOT" >/dev/null 2>&1 || true
fi

echo "MewHub Desktop removed (${MODE} mode). User data directories were left untouched."
