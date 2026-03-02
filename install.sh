#!/usr/bin/env bash
# =============================================================================
# meshhall-same Install / Upgrade Script
# =============================================================================
# Installs the NOAA SAME/EAS SDR decoder as a standalone systemd service.
# Runs independently of MeshHall - shares only the SQLite database by path.
#
# Usage:
#   Fresh install:   sudo bash install.sh
#   Upgrade:         sudo bash install.sh
#   Skip prompts:    sudo bash install.sh --yes
#   Custom paths:    sudo bash install.sh --install-dir /opt/meshhall-same \
#                                         --db-path /opt/meshhall/data/meshhall.db
#
# Prerequisites:
#   - MeshHall must be installed and have been run at least once so the
#     database schema (including the alerts table) has been created.
#   - RTL-SDR dongle connected and detected (check: lsusb | grep RTL)
#   - apt packages: rtl-sdr multimon-ng
#
# The installer will offer to install missing apt packages.
# =============================================================================

set -euo pipefail

# ── Defaults ──────────────────────────────────────────────────────────────────
INSTALL_DIR="/opt/meshhall-same"
SERVICE_USER="meshhall-same"
DB_PATH="/opt/meshhall/data/meshhall.db"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASSUME_YES=false
FRESH_INSTALL=false

# Color helpers (disabled if not a terminal)
if [ -t 1 ]; then
    RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'
else
    RED=''; YELLOW=''; GREEN=''; CYAN=''; BOLD=''; RESET=''
fi

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
ok()      { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
header()  { echo -e "\n${BOLD}=== $* ===${RESET}"; }
die()     { error "$*"; exit 1; }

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

# ── Argument parsing ──────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --yes|-y)           ASSUME_YES=true ;;
        --install-dir)      INSTALL_DIR="$2"; shift ;;
        --install-dir=*)    INSTALL_DIR="${1#*=}" ;;
        --db-path)          DB_PATH="$2"; shift ;;
        --db-path=*)        DB_PATH="${1#*=}" ;;
        --help|-h)
            echo "Usage: sudo bash install.sh [OPTIONS]"
            echo ""
            echo "  --yes               Skip all confirmation prompts."
            echo "  --install-dir PATH  Where to install (default: /opt/meshhall-same)."
            echo "  --db-path PATH      MeshHall database path (default: /opt/meshhall/data/meshhall.db)."
            exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
    shift
done

# ── Pre-flight checks ─────────────────────────────────────────────────────────
header "meshhall-same Installer"

[ "$EUID" -eq 0 ] || die "This script must be run as root (use sudo)."

# Verify we're running from the source directory
[ -f "$SCRIPT_DIR/same_decoder.py" ] || \
    die "same_decoder.py not found. Run this script from the meshhall-same source directory."
[ -f "$SCRIPT_DIR/meshhall-same.service" ] || \
    die "meshhall-same.service not found in source directory."

# Detect fresh install vs upgrade
if [ -f "$INSTALL_DIR/same_decoder.py" ]; then
    FRESH_INSTALL=false
    info "Existing installation detected at ${INSTALL_DIR} - running in upgrade mode."
else
    FRESH_INSTALL=true
    info "No existing installation found - running fresh install."
fi

# Warn if MeshHall database doesn't exist yet
if [ ! -f "$DB_PATH" ]; then
    echo ""
    warn "MeshHall database not found at: $DB_PATH"
    warn "MeshHall must be installed and started at least once before meshhall-same"
    warn "can write alerts to its database. The schema (alerts table) is created"
    warn "by MeshHall's weather plugin on first run."
    echo ""
    confirm "Continue anyway? (you can start meshhall-same after MeshHall runs once)" "default_no" \
        || { info "Installer cancelled."; exit 0; }
fi

# Warn if RTL-SDR dongle not detected
if ! lsusb 2>/dev/null | grep -qi "RTL\|2832\|2838"; then
    warn "No RTL-SDR dongle detected (lsusb shows nothing matching RTL/2832/2838)."
    warn "Continuing - the dongle may not be connected yet."
fi

# ── System dependencies ───────────────────────────────────────────────────────
header "System Dependencies"

MISSING_PKGS=()
for pkg in python3 python3-venv python3-pip rtl-sdr multimon-ng; do
    dpkg -s "$pkg" &>/dev/null || MISSING_PKGS+=("$pkg")
done

if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
    info "Missing packages: ${MISSING_PKGS[*]}"
    if confirm "Install missing packages?"; then
        apt-get update -qq
        apt-get install -y -qq "${MISSING_PKGS[@]}"
        ok "Packages installed."
    else
        # rtl-sdr and multimon-ng are required - python3 packages may already
        # be present under a different name on some distros
        warn "Skipped. meshhall-same will not work without rtl-sdr and multimon-ng."
    fi
else
    ok "All required packages already installed."
fi

# ── Service account ───────────────────────────────────────────────────────────
header "Service Account"

if id "$SERVICE_USER" &>/dev/null; then
    ok "User '${SERVICE_USER}' already exists."
else
    info "Creating system user '${SERVICE_USER}'..."
    useradd --system --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
    ok "User '${SERVICE_USER}' created."
fi

# plugdev: RTL-SDR USB access
# meshhall group: read access to the shared database directory
for grp in plugdev meshhall; do
    if getent group "$grp" &>/dev/null; then
        if id -nG "$SERVICE_USER" | grep -qw "$grp"; then
            ok "User '${SERVICE_USER}' already in group '${grp}'."
        else
            usermod -aG "$grp" "$SERVICE_USER"
            ok "Added '${SERVICE_USER}' to group '${grp}'."
        fi
    else
        warn "Group '${grp}' not found - skipping. (RTL-SDR or database access may fail.)"
    fi
done

# ── Stop service if upgrading ─────────────────────────────────────────────────
if ! $FRESH_INSTALL; then
    header "Stopping Service"
    if systemctl is-active --quiet meshhall-same 2>/dev/null; then
        info "Stopping meshhall-same..."
        systemctl stop meshhall-same
        ok "meshhall-same stopped."
    else
        info "meshhall-same is not running."
    fi
fi

# ── Deploy code ───────────────────────────────────────────────────────────────
header "Deploying Code"

mkdir -p "$INSTALL_DIR"
cp "$SCRIPT_DIR/same_decoder.py" "$INSTALL_DIR/same_decoder.py"
ok "same_decoder.py deployed."

# ── Systemd service file ──────────────────────────────────────────────────────
header "Systemd Service"

UNIT_SRC="$SCRIPT_DIR/meshhall-same.service"
UNIT_DST="/etc/systemd/system/meshhall-same.service"

# Patch the service file with the resolved install dir and db path before deploying.
# Substitutes __INSTALL_DIR__ and __DB_PATH__ placeholders if present; otherwise
# copies as-is (the shipped file uses hardcoded defaults for manual installs).
sed \
    -e "s|__INSTALL_DIR__|${INSTALL_DIR}|g" \
    -e "s|__DB_PATH__|${DB_PATH}|g" \
    "$UNIT_SRC" > "$UNIT_DST"

if ! $FRESH_INSTALL; then
    echo ""
    warn "The systemd unit file has been updated."
    warn "If you customised --freq or --device in the service file, check it now:"
    echo ""
    echo "    sudo nano $UNIT_DST"
    echo "    sudo systemctl daemon-reload"
    echo ""
fi

# Fix ownership
chown -R "$SERVICE_USER:$SERVICE_USER" "$INSTALL_DIR"
ok "Code deployed to ${INSTALL_DIR}."

# ── Virtual environment ───────────────────────────────────────────────────────
header "Python Virtual Environment"

VENV="$INSTALL_DIR/venv"

if [ ! -d "$VENV" ]; then
    info "Creating virtual environment..."
    sudo -u "$SERVICE_USER" python3 -m venv "$VENV"
    ok "Virtual environment created."
else
    ok "Virtual environment already exists."
fi

info "Installing/updating Python dependencies..."
sudo -u "$SERVICE_USER" "$VENV/bin/pip" install --quiet --no-cache-dir --upgrade pip
sudo -u "$SERVICE_USER" "$VENV/bin/pip" install --quiet --no-cache-dir aiosqlite
ok "Python dependencies up to date."

# Update the unit ExecStart to use our venv python
sed -i "s|^ExecStart=.*|ExecStart=${VENV}/bin/python ${INSTALL_DIR}/same_decoder.py \\\\|" "$UNIT_DST"

systemctl daemon-reload
ok "systemd daemon reloaded."

# ── NOAA frequency configuration ─────────────────────────────────────────────
if $FRESH_INSTALL; then
    header "NOAA Frequency Configuration"
    echo ""
    warn "You must set the correct NOAA WX frequency for your area."
    echo ""
    echo "  NOAA Weather Radio broadcasts on one of these frequencies (MHz):"
    echo "    162.400  162.425  162.450  162.475  162.500  162.525  162.550"
    echo ""
    echo "  Find the strongest station for your area:"
    echo "    https://www.nws.noaa.gov/nwr/coverage/station_listing.html"
    echo ""
    echo "  Edit the --freq argument in the service file:"
    echo "    sudo nano $UNIT_DST"
    echo "    sudo systemctl daemon-reload"
    echo ""
fi

# ── Enable service ────────────────────────────────────────────────────────────
header "Systemd Service"

if systemctl is-enabled --quiet meshhall-same 2>/dev/null; then
    ok "meshhall-same already enabled."
else
    if confirm "Enable meshhall-same to start on boot?"; then
        systemctl enable meshhall-same
        ok "meshhall-same enabled."
    else
        warn "Not enabled - start manually with: sudo systemctl start meshhall-same"
    fi
fi

# ── Start service ─────────────────────────────────────────────────────────────
header "Starting Service"

if $FRESH_INSTALL; then
    echo ""
    if confirm "Start meshhall-same now? (Set --freq first if you haven't.)" "default_no"; then
        systemctl start meshhall-same
        sleep 2
        if systemctl is-active --quiet meshhall-same; then
            ok "meshhall-same started successfully."
        else
            error "meshhall-same failed to start. Check logs:"
            journalctl -u meshhall-same -n 20 --no-pager
        fi
    else
        info "Run 'sudo systemctl start meshhall-same' when ready."
    fi
else
    if confirm "Start meshhall-same now?"; then
        systemctl start meshhall-same
        sleep 2
        if systemctl is-active --quiet meshhall-same; then
            ok "meshhall-same started successfully."
        else
            error "meshhall-same failed to start. Check logs:"
            journalctl -u meshhall-same -n 20 --no-pager
        fi
    fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
header "Done"

if $FRESH_INSTALL; then
    ok "meshhall-same installed to ${INSTALL_DIR}"
else
    ok "meshhall-same upgraded at ${INSTALL_DIR}"
fi

echo ""
echo "  Useful commands:"
echo "    sudo systemctl status meshhall-same"
echo "    journalctl -u meshhall-same -f"
echo "    sudo systemctl restart meshhall-same"
echo "    sudo systemctl stop meshhall-same"
echo ""
echo "  Service file (edit --freq here):"
echo "    sudo nano $UNIT_DST"
echo ""
