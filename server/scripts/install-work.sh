#!/usr/bin/env bash
# MewHub Work Mode One-Click Bootstrapper (Linux & macOS)
# Docs: https://github.com/mizaawa/mewhub/blob/main/docs/work-mode.md
set -euo pipefail

REPO_OWNER="mizaawa"
REPO_NAME="mewhub"
MANIFEST_BASE_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/latest/download/workpack-manifest.json"

AGENT="codex"
PORT="8443"
PORT_EXPLICIT="false"
DOMAIN=""
MIRROR=""
CHANNEL="stable"
BUNDLE=""
WITH_DOCKER="false"
WITH_DEV_TOOLS="false"
SKIP_TOOLCHAINS="false"
GO_VERSION="1.24.3"
NODE_VERSION="22.14.0"
NON_INTERACTIVE="false"
MEWHUB_HOME="${MEWHUB_HOME:-}"
HOME_EXPLICIT="false"
[[ -n "$MEWHUB_HOME" ]] && HOME_EXPLICIT="true"
PINNED_PUBKEY="${MEWHUB_WORKPACK_PUBKEY:-}"

log()  { printf '[mewhub-install] %s\n' "$*"; }
warn() { printf '[mewhub-install] WARNING: %s\n' "$*" >&2; }
die()  { printf '[mewhub-install] ERROR: %s\n' "$*" >&2; exit 1; }

agent_display_name() {
  case "$AGENT" in
    claude)   printf 'Claude Code' ;;
    opencode) printf 'OpenCode' ;;
    *)        printf 'Codex CLI' ;;
  esac
}

usage() {
  cat <<'EOF'
Usage: install-work.sh [OPTIONS]

Options:
  --agent <AGENT>        Agent runtime to install: codex, claude, or opencode (default: codex)
                         - codex:    port 8443, /opt/mewhub (or ~/.local/share/mewhub)
                         - claude:   port 8445, /opt/mewhub-claude (or ~/.local/share/mewhub-claude)
                         - opencode: port 8447, /opt/mewhub-opencode (or ~/.local/share/mewhub-opencode)
  --port <PORT>          HTTPS/WSS listen port (default: 8443 for codex, 8445 for claude, 8447 for opencode)
  --domain <DOMAIN>      Optional domain name for TLS certificate
  --mirror <PREFIX>      Optional GitHub download mirror prefix (e.g. https://ghproxy.net/)
  --channel <CHANNEL>    Release channel: stable or beta (default: stable)
  --bundle <FILE>        Install offline from a local MewHub-WorkPack-*.tar.gz file
  --home <DIR>           Override MEWHUB_HOME installation directory
  --with-docker          Install and enable Docker container isolation if missing
  --with-dev-tools       Install common developer toolchains (python3, node, ripgrep, gcc)
  --skip-toolchains      Skip installing built-in Go and Node.js toolchains
  --go-version <VER>     Go version to install when missing (default: 1.24.3)
  --node-version <VER>   Node.js LTS version to install when missing (default: 22.14.0)
  --non-interactive      Run without interactive prompts
  --pubkey <BASE64>      Optional Ed25519 public key to enforce manifest .sig verification
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent)
      [[ $# -ge 2 ]] || die "--agent requires a value (codex, claude, or opencode)"
      raw_agent="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
      case "$raw_agent" in
        codex|codex-cli|codex_cli)
          AGENT="codex"
          ;;
        claude|claude-code|claude_code)
          AGENT="claude"
          ;;
        opencode|open-code|open_code|opencode-ai)
          AGENT="opencode"
          ;;
        *)
          die "Invalid --agent value: $2 (expected codex, claude, or opencode)"
          ;;
      esac
      shift 2
      ;;
    --port)
      [[ $# -ge 2 ]] || die "--port requires a value"
      PORT="$2"
      PORT_EXPLICIT="true"
      shift 2
      ;;
    --domain)
      [[ $# -ge 2 ]] || die "--domain requires a value"
      DOMAIN="$2"
      shift 2
      ;;
    --mirror)
      [[ $# -ge 2 ]] || die "--mirror requires a value"
      MIRROR="$2"
      shift 2
      ;;
    --channel)
      [[ $# -ge 2 ]] || die "--channel requires a value"
      CHANNEL="$2"
      shift 2
      ;;
    --bundle)
      [[ $# -ge 2 ]] || die "--bundle requires a file path"
      BUNDLE="$2"
      shift 2
      ;;
    --home)
      [[ $# -ge 2 ]] || die "--home requires a directory path"
      MEWHUB_HOME="$2"
      HOME_EXPLICIT="true"
      shift 2
      ;;
    --with-docker)
      WITH_DOCKER="true"
      shift
      ;;
    --with-dev-tools)
      WITH_DEV_TOOLS="true"
      shift
      ;;
    --skip-toolchains)
      SKIP_TOOLCHAINS="true"
      shift
      ;;
    --go-version)
      [[ $# -ge 2 ]] || die "--go-version requires a value"
      GO_VERSION="$2"
      shift 2
      ;;
    --node-version)
      [[ $# -ge 2 ]] || die "--node-version requires a value"
      NODE_VERSION="$2"
      shift 2
      ;;
    --non-interactive)
      NON_INTERACTIVE="true"
      shift
      ;;
    --pubkey)
      [[ $# -ge 2 ]] || die "--pubkey requires a base64 key"
      PINNED_PUBKEY="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (use --help for usage)"
      ;;
  esac
done

SUDO=""
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  fi
fi

detect_platform() {
  local raw_os raw_arch
  raw_os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  raw_arch="$(uname -m | tr '[:upper:]' '[:lower:]')"

  case "$raw_os" in
    linux*)  OS="linux" ;;
    darwin*) OS="darwin" ;;
    *)       die "Unsupported operating system: $raw_os" ;;
  esac

  case "$raw_arch" in
    x86_64|amd64)   ARCH="x86_64" ;;
    aarch64|arm64)  ARCH="arm64" ;;
    *)              ARCH="$raw_arch" ;;
  esac

  PLATFORM="${OS}-${ARCH}"
  if [[ "$AGENT" == "claude" ]]; then
    if [[ "$PORT_EXPLICIT" == "false" ]]; then
      PORT="8445"
    fi
    if [[ "$HOME_EXPLICIT" == "false" || -z "$MEWHUB_HOME" ]]; then
      if [[ "$OS" == "linux" && "${EUID:-$(id -u)}" -eq 0 ]]; then
        MEWHUB_HOME="/opt/mewhub-claude"
      else
        MEWHUB_HOME="${HOME}/.local/share/mewhub-claude"
      fi
    fi
  elif [[ "$AGENT" == "opencode" ]]; then
    if [[ "$PORT_EXPLICIT" == "false" ]]; then
      PORT="8447"
    fi
    if [[ "$HOME_EXPLICIT" == "false" || -z "$MEWHUB_HOME" ]]; then
      if [[ "$OS" == "linux" && "${EUID:-$(id -u)}" -eq 0 ]]; then
        MEWHUB_HOME="/opt/mewhub-opencode"
      else
        MEWHUB_HOME="${HOME}/.local/share/mewhub-opencode"
      fi
    fi
  elif [[ -z "$MEWHUB_HOME" ]]; then
    if [[ "$OS" == "linux" && "${EUID:-$(id -u)}" -eq 0 ]]; then
      MEWHUB_HOME="/opt/mewhub"
    else
      MEWHUB_HOME="${HOME}/.local/share/mewhub"
    fi
  fi
}

detect_pkg_manager() {
  if command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
  elif command -v dnf >/dev/null 2>&1; then
    PKG_MGR="dnf"
  elif command -v microdnf >/dev/null 2>&1; then
    PKG_MGR="microdnf"
  elif command -v yum >/dev/null 2>&1; then
    PKG_MGR="yum"
  elif command -v zypper >/dev/null 2>&1; then
    PKG_MGR="zypper"
  elif command -v apk >/dev/null 2>&1; then
    PKG_MGR="apk"
  elif command -v pacman >/dev/null 2>&1; then
    PKG_MGR="pacman"
  elif command -v brew >/dev/null 2>&1; then
    PKG_MGR="brew"
  else
    PKG_MGR="none"
  fi
}

run_root() {
  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    "$@"
  elif [[ -n "$SUDO" ]]; then
    $SUDO "$@"
  else
    warn "Skipping privileged command (no root/sudo): $*"
    return 1
  fi
}

pkg_install() {
  local pkgs=("$@")
  [[ ${#pkgs[@]} -gt 0 ]] || return 0
  log "Installing missing packages via ${PKG_MGR}: ${pkgs[*]}"
  case "$PKG_MGR" in
    apt)
      run_root env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -qq || true
      run_root env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y -qq "${pkgs[@]}"
      ;;
    dnf)
      run_root dnf install -y -q "${pkgs[@]}"
      ;;
    microdnf)
      run_root microdnf install -y "${pkgs[@]}"
      ;;
    yum)
      run_root yum install -y -q "${pkgs[@]}"
      ;;
    zypper)
      run_root zypper --non-interactive install -y "${pkgs[@]}"
      ;;
    apk)
      run_root apk add --no-cache "${pkgs[@]}"
      ;;
    pacman)
      run_root pacman -Sy --noconfirm --needed "${pkgs[@]}"
      ;;
    brew)
      brew install "${pkgs[@]}"
      ;;
    *)
      warn "No supported package manager detected; please install manually: ${pkgs[*]}"
      return 1
      ;;
  esac
}

ensure_git() {
  if command -v git >/dev/null 2>&1 && git --version >/dev/null 2>&1; then
    log "Git verified: $(git --version)"
    return 0
  fi

  log "Git is not installed; installing git automatically..."
  if [[ "$OS" == "darwin" && "$PKG_MGR" != "brew" ]]; then
    warn "Homebrew is not available on macOS; please run 'xcode-select --install' to install Git."
    return 0
  fi

  if ! pkg_install git; then
    if [[ "${EUID:-$(id -u)}" -ne 0 && -z "$SUDO" ]]; then
      warn "Unable to install git automatically without root/sudo privileges. Please install git manually (package: 'git')."
    else
      warn "Automatic git installation via ${PKG_MGR} failed. Please install git manually and verify 'git --version'."
    fi
    return 0
  fi

  if command -v git >/dev/null 2>&1 && git --version >/dev/null 2>&1; then
    log "Git verified: $(git --version)"
  elif [[ "$OS" == "darwin" ]]; then
    warn "Git is still unavailable after installation attempt. Run 'xcode-select --install' or check your PATH."
  else
    warn "Git is still unavailable after installation attempt via ${PKG_MGR}. Please install git manually and ensure it is on PATH."
  fi
}

ensure_dependencies() {
  ensure_git

  local missing=()
  command -v curl >/dev/null 2>&1 || missing+=(curl)
  command -v tar  >/dev/null 2>&1 || missing+=(tar)
  command -v gzip >/dev/null 2>&1 || missing+=(gzip)
  command -v tmux >/dev/null 2>&1 || missing+=(tmux)

  if [[ "$OS" == "linux" ]]; then
    if [[ ! -f /etc/ssl/certs/ca-certificates.crt && ! -f /etc/pki/tls/certs/ca-bundle.crt ]]; then
      missing+=(ca-certificates)
    fi
    if ! command -v bwrap >/dev/null 2>&1; then
      missing+=(bubblewrap)
    fi
  fi

  if [[ ${#missing[@]} -gt 0 ]]; then
    pkg_install "${missing[@]}" || warn "Some optional dependencies could not be installed automatically."
  fi

  if [[ "$OS" == "linux" ]]; then
    configure_ubuntu_apparmor_bwrap
  fi

  if [[ "$WITH_DOCKER" == "true" ]] && ! command -v docker >/dev/null 2>&1; then
    install_docker
  fi

  if [[ "$WITH_DEV_TOOLS" == "true" ]]; then
    install_dev_tools
  fi
}

configure_ubuntu_apparmor_bwrap() {
  local restrict_file="/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
  if [[ -r "$restrict_file" ]] && [[ "$(cat "$restrict_file" 2>/dev/null || echo 0)" == "1" ]]; then
    if [[ -d /etc/apparmor.d && ! -f /etc/apparmor.d/mewhub-bwrap ]]; then
      log "Detected Ubuntu 24.04+ AppArmor userns restriction; configuring bwrap profile..."
      local profile_tmp
      profile_tmp="$(mktemp)"
      cat >"$profile_tmp" <<'EOF'
abi <abi/4.0>,
include <tunables/global>

profile mewhub-bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,
  include if exists <local/mewhub-bwrap>
}
EOF
      if run_root cp "$profile_tmp" /etc/apparmor.d/mewhub-bwrap; then
        run_root chmod 0644 /etc/apparmor.d/mewhub-bwrap || true
        if command -v apparmor_parser >/dev/null 2>&1; then
          run_root apparmor_parser -r /etc/apparmor.d/mewhub-bwrap || warn "Failed to reload AppArmor profile; bwrap may fall back."
        fi
      fi
      rm -f "$profile_tmp"
    fi
  fi
}

install_docker() {
  log "Installing Docker (--with-docker)..."
  case "$PKG_MGR" in
    apt)    pkg_install docker.io docker-compose-plugin || pkg_install docker.io || true ;;
    dnf|yum) pkg_install docker || true ;;
    apk)    pkg_install docker docker-cli-compose || true ;;
    pacman) pkg_install docker docker-compose || true ;;
    brew)   warn "On macOS, please install Docker Desktop or OrbStack manually." ;;
    *)      warn "Cannot auto-install Docker without a supported package manager." ;;
  esac
  if [[ "$OS" == "linux" ]] && command -v systemctl >/dev/null 2>&1; then
    run_root systemctl enable --now docker >/dev/null 2>&1 || true
  fi
}

install_dev_tools() {
  log "Installing developer toolchains (--with-dev-tools)..."
  case "$PKG_MGR" in
    apt)    pkg_install python3 python3-venv python3-pip nodejs npm ripgrep build-essential || true ;;
    dnf|yum) pkg_install python3 nodejs npm ripgrep gcc gcc-c++ make || true ;;
    apk)    pkg_install python3 py3-pip nodejs npm ripgrep build-base || true ;;
    pacman) pkg_install python nodejs npm ripgrep base-devel || true ;;
    brew)   pkg_install python3 node ripgrep || true ;;
    *)      warn "Skipping dev tools installation (unsupported package manager)." ;;
  esac
}

apply_mirror() {
  local url="$1"
  if [[ -z "$MIRROR" ]]; then
    printf '%s' "$url"
    return
  fi
  if [[ "$MIRROR" == *"{url}"* ]]; then
    printf '%s' "${MIRROR//\{url\}/$url}"
    return
  fi
  local prefix="${MIRROR%/}"
  printf '%s/%s' "$prefix" "$url"
}

compute_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print $NF}'
  else
    die "Neither sha256sum, shasum, nor openssl is available to verify checksums"
  fi
}

verify_manifest_sig_if_configured() {
  local manifest_file="$1"
  local sig_file="$2"
  [[ -n "$PINNED_PUBKEY" ]] || return 0
  [[ -s "$sig_file" ]] || die "Pinned public key set, but workpack-manifest.json.sig is missing or empty"

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$PINNED_PUBKEY" "$manifest_file" "$sig_file" <<'PY' || die "Ed25519 manifest signature verification failed"
import base64, sys
pub_b64, mpath, spath = sys.argv[1], sys.argv[2], sys.argv[3]
def dec(s):
    s = s.strip().replace('-', '+').replace('_', '/')
    s += '=' * ((4 - len(s) % 4) % 4)
    return base64.b64decode(s)
try:
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
except ImportError:
    sys.stderr.write("python cryptography module not installed; deferring strict signature verify to mewhubctl\n")
    sys.exit(0)
pub = Ed25519PublicKey.from_public_bytes(dec(pub_b64))
pub.verify(dec(open(spath, 'r', encoding='utf-8').read()), open(mpath, 'rb').read())
PY
  else
    warn "python3 not found for shell-level Ed25519 check; mewhubctl will enforce verification."
  fi
}

parse_manifest_fields() {
  local manifest_file="$1"
  local plat="$2"
  if command -v jq >/dev/null 2>&1; then
    PACK_VERSION="$(jq -r '.pack_version // empty' "$manifest_file")"
    ARTIFACT_URL="$(jq -r --arg p "$plat" '.artifacts[$p].url // empty' "$manifest_file")"
    ARTIFACT_SHA="$(jq -r --arg p "$plat" '.artifacts[$p].sha256 // empty' "$manifest_file")"
  elif command -v python3 >/dev/null 2>&1; then
    eval "$(python3 - "$manifest_file" "$plat" <<'PY'
import json, shlex, sys
data = json.load(open(sys.argv[1], 'r', encoding='utf-8'))
plat = sys.argv[2]
art = (data.get('artifacts') or {}).get(plat) or {}
print(f"PACK_VERSION={shlex.quote(str(data.get('pack_version', '')))}")
print(f"ARTIFACT_URL={shlex.quote(str(art.get('url', '')))}")
print(f"ARTIFACT_SHA={shlex.quote(str(art.get('sha256', '')))}")
PY
)"
  else
    PACK_VERSION="$(sed -n 's/.*"pack_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest_file" | head -n1)"
    ARTIFACT_URL="$(awk -v p="\"$plat\"" 'index($0,p){f=1} f && /"url"/{gsub(/.*"url"[[:space:]]*:[[:space:]]*"/,""); gsub(/".*/,""); print; exit}' "$manifest_file")"
    ARTIFACT_SHA="$(awk -v p="\"$plat\"" 'index($0,p){f=1} f && /"sha256"/{gsub(/.*"sha256"[[:space:]]*:[[:space:]]*"/,""); gsub(/".*/,""); print; exit}' "$manifest_file")"
  fi
}

build_from_source_fallback() {
  warn "Platform ${PLATFORM} has no prebuilt WorkPack binary; building mewhubd/mewhubctl/mewhub-watchdog from source..."
  if ! command -v go >/dev/null 2>&1; then
    log "Go toolchain missing; installing Go..."
    case "$PKG_MGR" in
      apt)    pkg_install golang-go || die "Failed to install Go" ;;
      dnf|yum) pkg_install golang || die "Failed to install Go" ;;
      apk)    pkg_install go || die "Failed to install Go" ;;
      pacman) pkg_install go || die "Failed to install Go" ;;
      brew)   pkg_install go || die "Failed to install Go" ;;
      *)      die "Please install Go 1.24+ manually to build on ${PLATFORM}" ;;
    esac
  fi

  local src_tmp=""
  src_tmp="$(mktemp -d)"
  trap 'rm -rf "${src_tmp:-}"' RETURN
  local clone_url
  clone_url="$(apply_mirror "https://github.com/${REPO_OWNER}/${REPO_NAME}.git")"
  git clone --depth 1 "$clone_url" "$src_tmp/repo"
  PACK_VERSION="source-$(date -u +%Y%m%d%H%M%S)"
  local rel_dir="${MEWHUB_HOME}/releases/${PACK_VERSION}"
  mkdir -p "${rel_dir}/bin" "${rel_dir}/templates" "${rel_dir}/pricing"
  (
    cd "$src_tmp/repo/server"
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "${rel_dir}/bin/mewhubd" ./cmd/mewhubd
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "${rel_dir}/bin/mewhubctl" ./cmd/mewhubctl
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "${rel_dir}/bin/mewhub-watchdog" ./cmd/mewhub-watchdog
  )
  cp -R "$src_tmp/repo/server/templates/." "${rel_dir}/templates/" 2>/dev/null || true
  cp -R "$src_tmp/repo/server/pricing/." "${rel_dir}/pricing/" 2>/dev/null || true
  case "$AGENT" in
    claude)   printf '{"pack_version":"%s","pack_serial":1,"agent_kind":"claude"}\n' "$PACK_VERSION" > "${rel_dir}/pack.json" ;;
    opencode) printf '{"pack_version":"%s","pack_serial":1,"agent_kind":"opencode"}\n' "$PACK_VERSION" > "${rel_dir}/pack.json" ;;
    *)        printf '{"pack_version":"%s","pack_serial":1,"codex_version":"external"}\n' "$PACK_VERSION" > "${rel_dir}/pack.json" ;;
  esac
  rm -rf "$src_tmp"
  trap - RETURN
  RELEASE_DIR="$rel_dir"
}

install_from_tarball() {
  local tarball="$1"
  local ver="$2"
  local rel_dir="${MEWHUB_HOME}/releases/${ver}"
  rm -rf "$rel_dir"
  mkdir -p "$rel_dir"
  tar -xzf "$tarball" -C "$rel_dir"
  chmod +x "${rel_dir}"/bin/* 2>/dev/null || true
  RELEASE_DIR="$rel_dir"
}

resolve_toolchain_paths() {
  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    INSTALL_BASE="/usr/local"
    GO_ROOT="/usr/local/go"
    NODE_ROOT="/usr/local/node"
    BIN_DIR="/usr/local/bin"
  else
    INSTALL_BASE="${HOME}/.local/opt"
    GO_ROOT="${HOME}/.local/opt/go"
    NODE_ROOT="${HOME}/.local/opt/node"
    BIN_DIR="${HOME}/.local/bin"
  fi
  mkdir -p "$INSTALL_BASE" "$BIN_DIR"
}

node_is_ge_18() {
  command -v node >/dev/null 2>&1 && \
    node -e 'process.exit(parseInt(process.versions.node.split(".")[0],10)>=18?0:1)' >/dev/null 2>&1
}

is_musl_linux() {
  [[ "$OS" == "linux" ]] || return 1
  if [[ "$PKG_MGR" == "apk" ]]; then
    return 0
  fi
  if command -v ldd >/dev/null 2>&1 && ldd --version 2>&1 | grep -qi musl; then
    return 0
  fi
  return 1
}

install_node_runtime() {
  local force_install="${1:-false}"
  if is_musl_linux; then
    if node_is_ge_18 && command -v npm >/dev/null 2>&1; then
      log "Using existing musl-compatible Node.js $(node -v) and npm $(npm -v)."
      return 0
    fi
    if [[ "$PKG_MGR" == "apk" ]]; then
      log "Installing Node.js and npm via apk (Alpine/musl)..."
      pkg_install nodejs npm || warn "Failed to install nodejs/npm via apk."
      return 0
    fi
    warn "Detected musl Linux without apk; skipping glibc Node.js tarball download. Please install Node.js >= 18 and npm manually."
    return 0
  fi
  local node_os="$OS" node_arch=""
  case "$ARCH" in
    x86_64) node_arch="x64" ;;
    arm64)  node_arch="arm64" ;;
    *)      warn "Unsupported architecture for automatic Node.js installation: ${ARCH}"; return 0 ;;
  esac

  local need_download="false"
  if [[ "$force_install" == "true" ]]; then
    need_download="true"
  else
    local node_missing="false"
    command -v node >/dev/null 2>&1 || node_missing="true"
    command -v npm  >/dev/null 2>&1 || node_missing="true"
    command -v npx  >/dev/null 2>&1 || node_missing="true"
    if [[ "$node_missing" == "true" ]]; then
      if [[ ! -x /usr/local/node/bin/node || ! -x /usr/local/node/bin/npm || ! -x /usr/local/node/bin/npx ]] && \
         [[ ! -x "${NODE_ROOT}/bin/node" || ! -x "${NODE_ROOT}/bin/npm" || ! -x "${NODE_ROOT}/bin/npx" ]]; then
        need_download="true"
      fi
    fi
  fi

  if [[ "$need_download" == "true" ]]; then
    local node_ext="tar.gz" tar_flag="-xzf"
    if [[ "$OS" == "linux" ]] && command -v xz >/dev/null 2>&1; then
      node_ext="tar.xz"
      tar_flag="-xJf"
    fi
    local node_url="https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-${node_os}-${node_arch}.${node_ext}"
    local node_tar="${WORK_TMP}/node-v${NODE_VERSION}-${node_os}-${node_arch}.${node_ext}"
    local node_extract="${WORK_TMP}/node-extract"
    log "Installing Node.js v${NODE_VERSION} (${node_os}-${node_arch}) into ${NODE_ROOT}..."
    local downloaded="false"
    if curl -fSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 --progress-bar "$node_url" -o "$node_tar"; then
      downloaded="true"
    elif [[ "$node_ext" == "tar.xz" ]]; then
      node_ext="tar.gz"
      tar_flag="-xzf"
      node_url="https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-${node_os}-${node_arch}.tar.gz"
      node_tar="${WORK_TMP}/node-v${NODE_VERSION}-${node_os}-${node_arch}.tar.gz"
      warn "Retrying Node.js download using .tar.gz fallback..."
      if curl -fSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 --progress-bar "$node_url" -o "$node_tar"; then
        downloaded="true"
      fi
    fi

    if [[ "$downloaded" == "true" ]]; then
      rm -rf "$node_extract"
      mkdir -p "$node_extract"
      if tar "$tar_flag" "$node_tar" -C "$node_extract"; then
        local unpacked_dir
        unpacked_dir="$(find "$node_extract" -mindepth 1 -maxdepth 1 -type d -name 'node-v*' | head -n1)"
        if [[ -n "$unpacked_dir" && -x "${unpacked_dir}/bin/node" ]]; then
          rm -rf "$NODE_ROOT"
          mv "$unpacked_dir" "$NODE_ROOT"
          log "Installed Node.js v${NODE_VERSION} at ${NODE_ROOT}"
        else
          warn "Extracted Node.js archive missing bin/node; skipping."
        fi
      else
        warn "Failed to extract Node.js archive from ${node_url}; skipping."
      fi
      rm -f "$node_tar"
      rm -rf "$node_extract"
    else
      if [[ -n "$BUNDLE" ]]; then
        warn "Offline bundle mode: unable to download Node.js v${NODE_VERSION} from ${node_url}; skipping."
      else
        warn "Failed to download Node.js v${NODE_VERSION} from ${node_url}; skipping."
      fi
    fi
  fi

  if [[ -x "${NODE_ROOT}/bin/node" ]]; then
    ln -sf "${NODE_ROOT}/bin/node" "${BIN_DIR}/node"
    [[ -x "${NODE_ROOT}/bin/npm" ]] && ln -sf "${NODE_ROOT}/bin/npm" "${BIN_DIR}/npm"
    [[ -x "${NODE_ROOT}/bin/npx" ]] && ln -sf "${NODE_ROOT}/bin/npx" "${BIN_DIR}/npx"
  elif [[ -x /usr/local/node/bin/node ]]; then
    command -v node >/dev/null 2>&1 || ln -sf /usr/local/node/bin/node "${BIN_DIR}/node"
    [[ -x /usr/local/node/bin/npm ]] && { command -v npm >/dev/null 2>&1 || ln -sf /usr/local/node/bin/npm "${BIN_DIR}/npm"; }
    [[ -x /usr/local/node/bin/npx ]] && { command -v npx >/dev/null 2>&1 || ln -sf /usr/local/node/bin/npx "${BIN_DIR}/npx"; }
  fi
}

install_dev_toolchains() {
  if [[ "$SKIP_TOOLCHAINS" == "true" ]]; then
    log "Skipping built-in Go and Node.js toolchain installation (--skip-toolchains)."
    return 0
  fi

  resolve_toolchain_paths
  local go_os="$OS" go_arch=""
  case "$ARCH" in
    x86_64) go_arch="amd64" ;;
    arm64)  go_arch="arm64" ;;
    *)      warn "Unsupported architecture for automatic Go/Node installation: ${ARCH}" ;;
  esac

  # Install Go if missing from PATH and /usr/local/go.
  if [[ -n "$go_arch" ]]; then
    if ! command -v go >/dev/null 2>&1 && [[ ! -x /usr/local/go/bin/go && ! -x "${GO_ROOT}/bin/go" ]]; then
      local go_url="https://go.dev/dl/go${GO_VERSION}.${go_os}-${go_arch}.tar.gz"
      local go_tar="${WORK_TMP}/go${GO_VERSION}.${go_os}-${go_arch}.tar.gz"
      local go_extract="${WORK_TMP}/go-extract"
      log "Installing Go ${GO_VERSION} (${go_os}-${go_arch}) into ${GO_ROOT}..."
      if curl -fSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 --progress-bar "$go_url" -o "$go_tar"; then
        rm -rf "$go_extract"
        mkdir -p "$go_extract"
        if tar -xzf "$go_tar" -C "$go_extract" && [[ -x "${go_extract}/go/bin/go" ]]; then
          rm -rf "$GO_ROOT"
          mv "${go_extract}/go" "$GO_ROOT"
          log "Installed Go ${GO_VERSION} at ${GO_ROOT}"
        else
          warn "Failed to extract Go tarball from ${go_url}; continuing without Go."
        fi
        rm -f "$go_tar"
        rm -rf "$go_extract"
      else
        if [[ -n "$BUNDLE" ]]; then
          warn "Offline bundle mode: unable to download Go ${GO_VERSION} from ${go_url}; skipping."
        else
          warn "Failed to download Go ${GO_VERSION} from ${go_url}; skipping."
        fi
      fi
    fi

    if [[ -x "${GO_ROOT}/bin/go" ]]; then
      ln -sf "${GO_ROOT}/bin/go" "${BIN_DIR}/go"
      [[ -x "${GO_ROOT}/bin/gofmt" ]] && ln -sf "${GO_ROOT}/bin/gofmt" "${BIN_DIR}/gofmt"
    elif [[ -x /usr/local/go/bin/go ]] && ! command -v go >/dev/null 2>&1; then
      ln -sf /usr/local/go/bin/go "${BIN_DIR}/go"
      [[ -x /usr/local/go/bin/gofmt ]] && ln -sf /usr/local/go/bin/gofmt "${BIN_DIR}/gofmt"
    fi
  fi

  install_node_runtime "false"

  export PATH="${BIN_DIR}:${GO_ROOT}/bin:${NODE_ROOT}/bin:/usr/local/go/bin:/usr/local/node/bin:${PATH}"
  if command -v go >/dev/null 2>&1; then
    log "Verified go: $(go version)"
  else
    warn "go is not available on PATH"
  fi
  if command -v node >/dev/null 2>&1; then
    log "Verified node: $(node -v)"
  else
    warn "node is not available on PATH"
  fi
  if command -v npm >/dev/null 2>&1; then
    log "Verified npm: $(npm -v)"
  else
    warn "npm is not available on PATH"
  fi
  if command -v npx >/dev/null 2>&1; then
    log "Verified npx: $(npx -v)"
  else
    warn "npx is not available on PATH"
  fi
}

install_claude_code_cli() {
  resolve_toolchain_paths
  export PATH="${BIN_DIR}:${NODE_ROOT}/bin:/usr/local/node/bin:${PATH}"

  if ! node_is_ge_18 || ! command -v npm >/dev/null 2>&1; then
    if [[ "$SKIP_TOOLCHAINS" == "true" ]]; then
      warn "Claude Code requires Node.js >= 18; installing Node.js v${NODE_VERSION} despite --skip-toolchains..."
    else
      log "Node.js >= 18 is missing or outdated; installing Node.js v${NODE_VERSION} for Claude Code..."
    fi
    install_node_runtime "true"
    export PATH="${BIN_DIR}:${NODE_ROOT}/bin:/usr/local/node/bin:${PATH}"
    if ! node_is_ge_18 || ! command -v npm >/dev/null 2>&1; then
      die "Claude Code requires Node.js >= 18 and npm, but a compatible Node.js runtime could not be installed."
    fi
  fi

  local npm_prefix_args=()
  local effective_prefix=""
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    local cur_prefix
    cur_prefix="$(npm prefix -g 2>/dev/null || true)"
    if [[ -z "$cur_prefix" || ! -w "$cur_prefix" || ! -w "${cur_prefix}/lib/node_modules" || ! -w "${cur_prefix}/bin" ]]; then
      mkdir -p "${HOME}/.local/bin" "${HOME}/.local/lib/node_modules"
      effective_prefix="${HOME}/.local"
      npm_prefix_args=(--prefix "$effective_prefix")
      export PATH="${HOME}/.local/bin:${PATH}"
    fi
  fi

  log "Installing @anthropic-ai/claude-code@latest via npm..."
  local npm_cmd=(npm install -g)
  [[ ${#npm_prefix_args[@]} -gt 0 ]] && npm_cmd+=("${npm_prefix_args[@]}")
  npm_cmd+=("@anthropic-ai/claude-code@latest")

  local installed="false"
  if [[ -n "$MIRROR" ]]; then
    if "${npm_cmd[@]}" --registry=https://registry.npmmirror.com; then
      installed="true"
    else
      warn "npmmirror install failed; retrying with default npm registry..."
      "${npm_cmd[@]}" && installed="true"
    fi
  else
    if "${npm_cmd[@]}"; then
      installed="true"
    else
      warn "Direct npm install failed; retrying with --registry=https://registry.npmmirror.com..."
      "${npm_cmd[@]}" --registry=https://registry.npmmirror.com && installed="true"
    fi
  fi
  [[ "$installed" == "true" ]] || die "Failed to install @anthropic-ai/claude-code@latest via npm."

  local claude_bin=""
  local cand
  local candidates=()
  [[ -n "$effective_prefix" ]] && candidates+=("${effective_prefix}/bin/claude")
  local global_prefix
  global_prefix="$(npm prefix -g 2>/dev/null || true)"
  [[ -n "$global_prefix" ]] && candidates+=("${global_prefix}/bin/claude")
  candidates+=("${NODE_ROOT}/bin/claude" "$(command -v claude 2>/dev/null || true)")
  for cand in "${candidates[@]}"; do
    if [[ -n "$cand" && -x "$cand" ]]; then
      claude_bin="$cand"
      break
    fi
  done
  [[ -n "$claude_bin" ]] || die "Claude Code CLI installed via npm, but executable 'claude' binary could not be located."

  mkdir -p "${MEWHUB_HOME}/bin"
  if [[ ! "$claude_bin" -ef "${BIN_DIR}/claude" ]]; then
    ln -sf "$claude_bin" "${BIN_DIR}/claude"
  fi
  if [[ ! "$claude_bin" -ef "${MEWHUB_HOME}/bin/claude" ]]; then
    ln -sf "$claude_bin" "${MEWHUB_HOME}/bin/claude"
  fi

  local claude_ver
  claude_ver="$("${MEWHUB_HOME}/bin/claude" --version 2>/dev/null)" \
    || die "Claude Code CLI verification failed (${MEWHUB_HOME}/bin/claude --version returned an error)."
  log "Verified Claude Code CLI: ${claude_ver} (${MEWHUB_HOME}/bin/claude)"
}

install_opencode_cli() {
  resolve_toolchain_paths
  export PATH="${BIN_DIR}:${NODE_ROOT}/bin:/usr/local/node/bin:${PATH}"

  if ! node_is_ge_18 || ! command -v npm >/dev/null 2>&1; then
    if [[ "$SKIP_TOOLCHAINS" == "true" ]]; then
      warn "OpenCode CLI requires Node.js >= 18; installing Node.js v${NODE_VERSION} despite --skip-toolchains..."
    else
      log "Node.js >= 18 is missing or outdated; installing Node.js v${NODE_VERSION} for OpenCode CLI..."
    fi
    install_node_runtime "true"
    export PATH="${BIN_DIR}:${NODE_ROOT}/bin:/usr/local/node/bin:${PATH}"
    if ! node_is_ge_18 || ! command -v npm >/dev/null 2>&1; then
      die "OpenCode CLI requires Node.js >= 18 and npm, but a compatible Node.js runtime could not be installed."
    fi
  fi

  local npm_prefix_args=()
  local effective_prefix=""
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    local cur_prefix
    cur_prefix="$(npm prefix -g 2>/dev/null || true)"
    if [[ -z "$cur_prefix" || ! -w "$cur_prefix" || ! -w "${cur_prefix}/lib/node_modules" || ! -w "${cur_prefix}/bin" ]]; then
      mkdir -p "${HOME}/.local/bin" "${HOME}/.local/lib/node_modules"
      effective_prefix="${HOME}/.local"
      npm_prefix_args=(--prefix "$effective_prefix")
      export PATH="${HOME}/.local/bin:${PATH}"
    fi
  fi

  try_npm_pkg() {
    local pkg="$1"
    local npm_cmd=(npm install -g)
    [[ ${#npm_prefix_args[@]} -gt 0 ]] && npm_cmd+=("${npm_prefix_args[@]}")
    npm_cmd+=("$pkg")
    if [[ -n "$MIRROR" ]]; then
      "${npm_cmd[@]}" --registry=https://registry.npmmirror.com && return 0
      warn "npmmirror install of ${pkg} failed; retrying with default npm registry..."
      "${npm_cmd[@]}" && return 0
    else
      "${npm_cmd[@]}" && return 0
      warn "Direct npm install of ${pkg} failed; retrying with --registry=https://registry.npmmirror.com..."
      "${npm_cmd[@]}" --registry=https://registry.npmmirror.com && return 0
    fi
    return 1
  }

  local installed_pkg=""
  log "Installing @opencode/cli@latest via npm..."
  if try_npm_pkg "@opencode/cli@latest"; then
    installed_pkg="@opencode/cli"
  else
    warn "@opencode/cli@latest install failed; falling back to opencode-ai@latest..."
    if try_npm_pkg "opencode-ai@latest"; then
      installed_pkg="opencode-ai"
    fi
  fi
  [[ -n "$installed_pkg" ]] || die "Failed to install @opencode/cli@latest or opencode-ai@latest via npm."

  local global_prefix
  global_prefix="$(npm prefix -g 2>/dev/null || true)"
  local postinstall_base="${effective_prefix:-$global_prefix}"
  if [[ -n "$postinstall_base" && -f "${postinstall_base}/lib/node_modules/${installed_pkg}/postinstall.mjs" ]]; then
    # npm v12+ may block postinstall scripts via allowScripts; run postinstall.mjs explicitly if needed.
    if [[ ! -x "${postinstall_base}/bin/opencode" ]] || ! "${postinstall_base}/bin/opencode" --version >/dev/null 2>&1; then
      log "Running ${installed_pkg} postinstall.mjs to finalize native binary..."
      node "${postinstall_base}/lib/node_modules/${installed_pkg}/postinstall.mjs" || true
    fi
  fi

  local opencode_bin=""
  local cand
  local candidates=()
  [[ -n "$effective_prefix" ]] && candidates+=("${effective_prefix}/bin/opencode")
  [[ -n "$global_prefix" ]] && candidates+=("${global_prefix}/bin/opencode")
  candidates+=("${NODE_ROOT}/bin/opencode" "${HOME}/.opencode/bin/opencode" "$(command -v opencode 2>/dev/null || true)")
  for cand in "${candidates[@]}"; do
    if [[ -n "$cand" && -x "$cand" ]]; then
      opencode_bin="$cand"
      break
    fi
  done
  [[ -n "$opencode_bin" ]] || die "OpenCode CLI installed via npm, but executable 'opencode' binary could not be located."

  mkdir -p "${MEWHUB_HOME}/bin"
  if [[ ! "$opencode_bin" -ef "${BIN_DIR}/opencode" ]]; then
    ln -sf "$opencode_bin" "${BIN_DIR}/opencode"
  fi
  if [[ ! "$opencode_bin" -ef "${MEWHUB_HOME}/bin/opencode" ]]; then
    ln -sf "$opencode_bin" "${MEWHUB_HOME}/bin/opencode"
  fi

  local opencode_ver
  opencode_ver="$("${MEWHUB_HOME}/bin/opencode" --version 2>/dev/null)" \
    || die "OpenCode CLI verification failed (${MEWHUB_HOME}/bin/opencode --version returned an error)."
  log "Verified OpenCode CLI: ${opencode_ver} (${MEWHUB_HOME}/bin/opencode)"
}

main() {
  detect_platform
  detect_pkg_manager
  log "Agent runtime: $(agent_display_name) (--agent ${AGENT})"
  log "Detected platform: ${PLATFORM} (package manager: ${PKG_MGR})"
  log "Target listen port: ${PORT}"
  log "Target MEWHUB_HOME: ${MEWHUB_HOME}"

  ensure_dependencies
  mkdir -p "${MEWHUB_HOME}/releases" "${MEWHUB_HOME}/staging" "${MEWHUB_HOME}/state" "${MEWHUB_HOME}/logs"

  WORK_TMP="$(mktemp -d)"
  trap 'rm -rf "$WORK_TMP"' EXIT

  PACK_VERSION=""
  ARTIFACT_URL=""
  ARTIFACT_SHA=""
  RELEASE_DIR=""

  if [[ -n "$BUNDLE" ]]; then
    [[ -f "$BUNDLE" ]] || die "Local bundle not found: $BUNDLE"
    log "Installing offline bundle: $BUNDLE"
    PACK_VERSION="bundle-$(compute_sha256 "$BUNDLE" | cut -c1-12)"
    install_from_tarball "$BUNDLE" "$PACK_VERSION"
  else
    case "$PLATFORM" in
      linux-x86_64|linux-arm64|darwin-arm64|darwin-x86_64)
        local manifest_url sig_url tarball_url tarball_path actual_sha expected_sha
        manifest_url="$(apply_mirror "$MANIFEST_BASE_URL")"
        sig_url="${manifest_url}.sig"
        log "Fetching WorkPack manifest from ${manifest_url}..."
        curl -fsSL --retry 3 --connect-timeout 15 "$manifest_url" -o "${WORK_TMP}/workpack-manifest.json" \
          || die "Failed to download workpack-manifest.json (try --mirror https://ghproxy.net/)"

        if [[ -n "$PINNED_PUBKEY" ]]; then
          curl -fsSL --retry 2 --connect-timeout 10 "$sig_url" -o "${WORK_TMP}/workpack-manifest.json.sig" \
            || die "Failed to download workpack-manifest.json.sig"
          verify_manifest_sig_if_configured "${WORK_TMP}/workpack-manifest.json" "${WORK_TMP}/workpack-manifest.json.sig"
        fi

        parse_manifest_fields "${WORK_TMP}/workpack-manifest.json" "$PLATFORM"
        [[ -n "$PACK_VERSION" ]] || die "Manifest missing pack_version"
        [[ -n "$ARTIFACT_URL" ]] || die "Manifest has no artifact for ${PLATFORM}"
        [[ -n "$ARTIFACT_SHA" ]] || die "Manifest missing sha256 for ${PLATFORM}"

        tarball_url="$(apply_mirror "$ARTIFACT_URL")"
        tarball_path="${WORK_TMP}/MewHub-WorkPack-${PACK_VERSION}-${PLATFORM}.tar.gz"
        log "Downloading WorkPack ${PACK_VERSION} (${PLATFORM})..."
        curl -fL --retry 3 --connect-timeout 15 "$tarball_url" -o "$tarball_path" \
          || die "Failed to download WorkPack tarball from ${tarball_url}"

        actual_sha="$(compute_sha256 "$tarball_path" | tr '[:upper:]' '[:lower:]')"
        expected_sha="$(printf '%s' "$ARTIFACT_SHA" | tr '[:upper:]' '[:lower:]')"
        if [[ "$actual_sha" != "$expected_sha" ]]; then
          die "SHA-256 mismatch! expected=${ARTIFACT_SHA} actual=${actual_sha}"
        fi
        log "Verified SHA-256: ${actual_sha}"
        install_from_tarball "$tarball_path" "$PACK_VERSION"
        ;;
      *)
        build_from_source_fallback
        ;;
    esac
  fi

  # Atomically point $MEWHUB_HOME/current -> $RELEASE_DIR
  ln -sfn "$RELEASE_DIR" "${MEWHUB_HOME}/current.tmp"
  if mv -Tf "${MEWHUB_HOME}/current.tmp" "${MEWHUB_HOME}/current" 2>/dev/null; then
    :
  elif [[ "$OS" == "darwin" ]] && mv -hf "${MEWHUB_HOME}/current.tmp" "${MEWHUB_HOME}/current" 2>/dev/null; then
    :
  else
    rm -f "${MEWHUB_HOME}/current.tmp"
    ln -sfn "$RELEASE_DIR" "${MEWHUB_HOME}/current"
  fi

  # Expose mewhubctl (and mewhubctl-claude / mewhubctl-opencode wrappers) on PATH without disturbing existing Codex installs.
  if [[ -x "${MEWHUB_HOME}/current/bin/mewhubctl" ]]; then
    local ctl_bin_dir
    if [[ "${EUID:-$(id -u)}" -eq 0 && -d /usr/local/bin ]]; then
      ctl_bin_dir="/usr/local/bin"
    else
      ctl_bin_dir="${HOME}/.local/bin"
      mkdir -p "$ctl_bin_dir"
    fi

    if [[ "$AGENT" == "codex" || ! -e "${ctl_bin_dir}/mewhubctl" ]]; then
      ln -sf "${MEWHUB_HOME}/current/bin/mewhubctl" "${ctl_bin_dir}/mewhubctl"
    fi

    if [[ "$AGENT" == "claude" || "$AGENT" == "opencode" ]]; then
      local quoted_home wrapper_path
      quoted_home="$(printf '%q' "$MEWHUB_HOME")"
      wrapper_path="${ctl_bin_dir}/mewhubctl-${AGENT}"
      cat >"$wrapper_path" <<EOF
#!/usr/bin/env bash
export MEWHUB_HOME=${quoted_home}
exec ${quoted_home}/current/bin/mewhubctl --home ${quoted_home} --agent ${AGENT} "\$@"
EOF
      chmod 0755 "$wrapper_path"
      log "Installed wrapper command: ${wrapper_path}"
    fi
  fi

  install_dev_toolchains
  if [[ "$AGENT" == "claude" ]]; then
    install_claude_code_cli
  elif [[ "$AGENT" == "opencode" ]]; then
    install_opencode_cli
  fi

  local ctl_bin="${MEWHUB_HOME}/current/bin/mewhubctl"
  [[ -x "$ctl_bin" ]] || die "mewhubctl binary missing in ${RELEASE_DIR}/bin"

  local ctl_args=(install --apply --home "$MEWHUB_HOME" --port "$PORT" --channel "$CHANNEL" --agent "$AGENT")
  [[ -n "$DOMAIN" ]] && ctl_args+=(--domain "$DOMAIN")
  [[ "$WITH_DOCKER" == "true" ]] && ctl_args+=(--with-docker)
  [[ "$NON_INTERACTIVE" == "true" ]] && ctl_args+=(--non-interactive)

  rm -rf "$WORK_TMP"
  trap - EXIT

  log "Handing off $(agent_display_name) service installation (port ${PORT}, home ${MEWHUB_HOME}) to mewhubctl..."
  exec "$ctl_bin" "${ctl_args[@]}"
}

main "$@"
