#!/usr/bin/env bash
#
# SYNOPSIS
#     Uninstalls the Tenable Nessus Agent from a Red Hat family Linux server
#     and removes any leftover files.
#
# USAGE
#     sudo ./Uninstall-NessusAgent.sh
#
# NOTES
#     No Red Hat version parameter is needed: the installed package is removed by name.
#     Events are written to syslog / journald with the tag "NessusAgentInstaller"
#     (equivalent of the Windows Application event log source), using the same event IDs:
#         3000 = information (removal completed)
#         4000 = error (package removal failed)
#
#     Exit codes:
#       0 = success
#       1 = completed with errors (package removal failed) or not run as root

set -u

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
LOG_TAG="NessusAgentInstaller"
SERVICE_NAME="nessusagent"
PACKAGE_NAME="NessusAgent"
INSTALL_PATH="/opt/nessus_agent"

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: this script must be run as root." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_CYAN=$'\033[36m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'; C_RESET=$'\033[0m'
else
    C_CYAN=""; C_YELLOW=""; C_RED=""; C_GREEN=""; C_RESET=""
fi

say() {   # say <color> <message>
    printf '%s%s%s\n' "$1" "$2" "$C_RESET"
}

# Equivalent of Write-EventLog: syslog / journald entry with an event ID
event_log() {   # event_log <info|err> <event id> <message>
    logger -t "$LOG_TAG" -p "user.$1" "EventId=$2 $3" 2>/dev/null || true
}

failed=0
rpm_exit=0

say "$C_CYAN" "Searching for Tenable Nessus Agent..."

# ---------------------------------------------------------------------------
# 1. Find the installed package
# ---------------------------------------------------------------------------
if installed_version="$(rpm -q --queryformat '%{VERSION}-%{RELEASE}' "$PACKAGE_NAME" 2>/dev/null)"; then
    say "$C_YELLOW" "Found version $installed_version ($PACKAGE_NAME). Uninstalling..."

    # Stop the service first so files are not in use
    systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
    systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true

    # -----------------------------------------------------------------------
    # 2. Execute package removal
    # -----------------------------------------------------------------------
    rpm_output="$(rpm -e "$PACKAGE_NAME" 2>&1)" && rpm_exit=0 || rpm_exit=$?

    if [[ $rpm_exit -ne 0 ]]; then
        failed=1
        event_log err 4000 "RPM uninstallation failed with code $rpm_exit. $rpm_output"
        say "$C_RED" "RPM uninstallation failed (code $rpm_exit). Proceeding with manual cleanup..."
        printf '    | %s\n' "$rpm_output"
    fi
else
    say "$C_YELLOW" "Nessus Agent not found in the RPM database. Checking for manual leftovers..."
fi

# ---------------------------------------------------------------------------
# 3. Manual cleanup (files and folders)
# ---------------------------------------------------------------------------
if [[ -d "$INSTALL_PATH" ]]; then
    say "" "Removing leftover files at $INSTALL_PATH..."

    # Stop the service / processes just in case they are hung
    systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
    pkill -f "$INSTALL_PATH/sbin/" >/dev/null 2>&1 || true
    sleep 2

    if rm -rf -- "$INSTALL_PATH" 2>/dev/null && [[ ! -e "$INSTALL_PATH" ]]; then
        say "$C_GREEN" "Files removed successfully."
    else
        say "$C_YELLOW" "WARNING: Could not remove all files. They may be in use. A reboot may be required."
    fi
fi

# ---------------------------------------------------------------------------
# 4. Manual cleanup (leftover systemd unit files, if any)
# ---------------------------------------------------------------------------
unit_removed=0
for unit in "/etc/systemd/system/${SERVICE_NAME}.service" "/usr/lib/systemd/system/${SERVICE_NAME}.service" "/lib/systemd/system/${SERVICE_NAME}.service"; do
    if [[ -e "$unit" ]]; then
        say "" "Removing leftover service unit $unit..."
        rm -f -- "$unit" 2>/dev/null && unit_removed=1
    fi
done
if [[ $unit_removed -eq 1 ]]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------------------
# 5. Final logging
# ---------------------------------------------------------------------------
event_log info 3000 "Tenable Nessus Agent removal and manual cleanup completed."
if [[ $failed -eq 1 ]]; then
    say "$C_YELLOW" "Status: completed with errors (RPM exit code $rpm_exit)"
    exit 1
fi
say "$C_GREEN" "Status: OK"
exit 0
