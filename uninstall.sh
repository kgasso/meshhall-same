#!/usr/bin/env bash
# =============================================================================
# meshhall-same Uninstall Script
# =============================================================================
# Usage:
#   sudo bash uninstall.sh                          # remove everything
#   sudo bash uninstall.sh --yes                    # skip confirmation prompts
#   sudo bash uninstall.sh --install-dir /opt/...   # custom install path
#
# What this removes:
#   - systemd service (stopped, disabled, unit file deleted)
#   - /opt/meshhall-same/  (decoder script, venv)
#   - meshhall-same system user and group
#
# What this does NOT touch:
#   - The MeshHall database (/opt/meshhall/data/meshhall.db)
#   - The MeshHall installation
#   - Any alerts already written to the database
#
# The database is owned and managed by MeshHall - uninstalling meshhall-same
# does not affect it. Alerts already decoded will remain queryable via !alerts.
# =============================================================================

set -euo pipefail

# ── Defaults ──────────────────────────────────────────────────────────────────
INSTALL_DIR="/opt/meshhall-same"
SERVICE_USER="meshhall-same"
ASSUME_YES=false

# ── Color helpers ─────────────────────────────────────────────────────────────
if [ -t 1 ]; then
    RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; CYAN=''; BOLD=''; RESET=''
fi

info()   { echo -e "${CYAN}[INFO]${RESET}  $*"; }
ok()     { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()   { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()  { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
header() { echo -e "\n${BOLD}=== $* ===${RESET}"; }
die()    { error "$*"; exit 1; }

confirm() {
    local prompt="$1"
    local default="${2:-default_yes}"
    if $ASSUME_YES; then return 0; fi
    if [ "$default" = "default_yes" ]; then
        read -rp "$(echo -e "${YELLOW}?${RESET} $prompt [Y/n] ")" reply
        [[ "${reply:-y}" =~ ^[Yy]$ ]]
    else
        read -rp "$(echo -e "${YELLOW}?${RESET} $prompt [y/N] ")" reply
        [[ "${reply:-n}" =~ ^[Yy]$ ]]
    fi
}

# ── Argument parsing ───────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --yes|-y)            ASSUME_YES=true ;;
        --install-dir)       INSTALL_DIR="$2"; shift ;;
        --install-dir=*)     INSTALL_DIR="${1#*=}" ;;
        --help|-h)
            echo "Usage: sudo bash uninstall.sh [--yes] [--install-dir PATH]"
            echo ""
            echo "  --yes               Skip all confirmation prompts."
            echo "  --install-dir PATH  Installation path (default: /opt/meshhall-same)."
            echo ""
            echo "The MeshHall database is not touched - alerts already decoded are preserved."
            exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
    shift
done

# ── Pre-flight ─────────────────────────────────────────────────────────────────
header "meshhall-same Uninstaller"

[ "$EUID" -eq 0 ] || die "This script must be run as root (use sudo)."

if [ ! -d "$INSTALL_DIR" ] && ! id "$SERVICE_USER" &>/dev/null; then
    die "meshhall-same does not appear to be installed (no directory at $INSTALL_DIR and no '$SERVICE_USER' user)."
fi

# ── Summarize what will be removed ────────────────────────────────────────────
echo ""
info "This will remove:"
echo "    - systemd service: meshhall-same"
echo "    - /etc/systemd/system/meshhall-same.service"
echo "    - $INSTALL_DIR/  (decoder script, venv)"
echo "    - system user/group: $SERVICE_USER"
echo ""
info "This will NOT touch:"
echo "    - The MeshHall database or installation"
echo "    - Alerts already written to the database"
echo ""

confirm "Proceed with uninstall?" "default_no" || { info "Uninstall cancelled."; exit 0; }

# ── Stop and disable service ───────────────────────────────────────────────────
header "Stopping Service"

if systemctl is-active --quiet meshhall-same 2>/dev/null; then
    info "Stopping meshhall-same..."
    systemctl stop meshhall-same
    ok "meshhall-same stopped."
else
    info "meshhall-same is not running."
fi

if systemctl is-enabled --quiet meshhall-same 2>/dev/null; then
    info "Disabling meshhall-same..."
    systemctl disable meshhall-same
    ok "meshhall-same disabled."
fi

# ── Remove systemd unit file ───────────────────────────────────────────────────
header "Removing Systemd Unit File"

UNIT="/etc/systemd/system/meshhall-same.service"
if [ -f "$UNIT" ]; then
    rm -f "$UNIT"
    ok "Removed $UNIT"
else
    info "$UNIT not found - skipping."
fi

systemctl daemon-reload
ok "systemd daemon reloaded."

# ── Remove installation directory ─────────────────────────────────────────────
header "Removing Installation Files"

if [ -d "$INSTALL_DIR" ]; then
    info "Removing ${INSTALL_DIR}..."
    rm -rf "$INSTALL_DIR"
    ok "${INSTALL_DIR} removed."
else
    info "${INSTALL_DIR} not found - skipping."
fi

# ── Remove service user ────────────────────────────────────────────────────────
header "Removing Service Account"

if id "$SERVICE_USER" &>/dev/null; then
    info "Removing user '${SERVICE_USER}'..."
    userdel "$SERVICE_USER"
    ok "User '${SERVICE_USER}' removed."
else
    info "User '${SERVICE_USER}' not found - skipping."
fi

if getent group "$SERVICE_USER" &>/dev/null; then
    groupdel "$SERVICE_USER" 2>/dev/null && ok "Group '${SERVICE_USER}' removed." || true
fi

# ── Summary ────────────────────────────────────────────────────────────────────
header "Done"

ok "meshhall-same uninstalled."
echo ""
info "The MeshHall database is untouched."
info "Alerts already decoded remain in the database and are still queryable via !alerts."
echo ""
