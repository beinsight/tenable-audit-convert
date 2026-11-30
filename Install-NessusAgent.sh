#!/usr/bin/env bash
#
# SYNOPSIS
#     Installs and links the Tenable Nessus Agent on a Red Hat family Linux server.
#
# USAGE
#     Install-NessusAgent.sh -e <INT|VAL|PROD> -z <DMZ|DCF> -r <7|8|9|...>
#     Install-NessusAgent.sh <ENV> <NetworkZone> <RhelVersion>      (positional form)
#
#     -e, --env     INT | VAL | PROD   (default: PROD)
#     -z, --zone    DMZ | DCF          (required)
#     -r, --rhel    Red Hat major version: 7, 8, 9 or above (9 and above use the "el9" package).
#                   If omitted, it is detected automatically from /etc/os-release.
#     -h, --help    Show this help
#
# EXAMPLES
#     ./Install-NessusAgent.sh -e PROD -z DCF -r 8
#     ./Install-NessusAgent.sh INT DMZ 9
#
# NOTES
#     The RPM must be in the same folder as this script and named:
#         NessusAgent-<version>-el<7|8|9>.<arch>.rpm      (e.g. NessusAgent-11.2.4-el8.x86_64.rpm)
#     The older "-es<7|8|9>" naming is also accepted.
#     If several versions exist for the selected Red Hat version, the highest one is used.
#     Must be run as root.
#
#     Exit codes:
#       0 = success (installed / already installed)
#       1 = configuration or prerequisite error (bad parameters, RPM missing, not root)
#       2 = installation failed
#       3 = linking failed (command error, or the agent still shows as not linked afterwards)
#       4 = unexpected error

set -u
set -E

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NESSUSCLI="/opt/nessus_agent/sbin/nessuscli"
SERVICE_NAME="nessusagent"
PACKAGE_NAME="NessusAgent"

LOG_DIR="/var/log/NessusAgentInstall"
LOG_FILE="$LOG_DIR/Install-NessusAgent.log"
RPM_LOG_FILE="$LOG_DIR/NessusAgent-rpm.log"

# ---------------------------------------------------------------------------
# Logging & Error Management
# ---------------------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
    echo "ERROR: this script must be run as root." >&2
    exit 1
fi

mkdir -p "$LOG_DIR" || { echo "ERROR: cannot create log directory $LOG_DIR." >&2; exit 1; }

log() {
    local level="$1"; shift
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [$level] $*"
    echo "$line" >> "$LOG_FILE"
    if [[ -t 1 ]]; then
        case "$level" in
            WARN)  printf '\033[33m%s\033[0m\n' "$line" ;;
            ERROR) printf '\033[31m%s\033[0m\n' "$line" ;;
            *)     printf '%s\n' "$line" ;;
        esac
    else
        printf '%s\n' "$line"
    fi
}

exit_script() {
    local code="$1" message="$2"
    if [[ $code -eq 0 ]]; then log INFO "$message"; else log ERROR "$message"; fi
    log INFO "Script finished with exit code $code."
    exit "$code"
}

# Runs nessuscli, captures stdout + stderr into the log.
# Results are returned in CLI_EXIT and CLI_OUT.
CLI_EXIT=0
CLI_OUT=""
invoke_nessuscli() {
    local safe_args=() a
    for a in "$@"; do
        case "$a" in
            --key=*) safe_args+=("--key=********") ;;   # hide the key from the log
            *)       safe_args+=("$a") ;;
        esac
    done
    log INFO "Running: nessuscli ${safe_args[*]}"

    CLI_OUT="$("$NESSUSCLI" "$@" 2>&1)" && CLI_EXIT=0 || CLI_EXIT=$?
    local l
    while IFS= read -r l; do
        [[ -n "${l//[[:space:]]/}" ]] && echo "    | $l" >> "$LOG_FILE"
    done <<< "$CLI_OUT"
    log INFO "nessuscli exited with code $CLI_EXIT."
}

on_unhandled_error() {
    log ERROR "Unhandled error (line $1, exit status $2)."
    log INFO "Script finished with exit code 4."
    exit 4
}
trap 'on_unhandled_error $LINENO $?' ERR

usage() {
    sed -n '3,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# ---------------------------------------------------------------------------
# 0. Parameters
# ---------------------------------------------------------------------------
ENVIRONMENT="PROD"
NETWORK_ZONE=""
# Fallback Red Hat major version, used only if -r is omitted AND detection fails
LATEST_RHEL_VERSION=9
RHEL_VERSION=""
positional=()

need_value() { [[ $2 -ge 2 ]] || { echo "ERROR: option $1 requires a value." >&2; exit 1; }; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        -e|--env)    need_value "$1" $#; ENVIRONMENT="$2";  shift 2 ;;
        --env=*)     ENVIRONMENT="${1#*=}";  shift ;;
        -z|--zone)   need_value "$1" $#; NETWORK_ZONE="$2"; shift 2 ;;
        --zone=*)    NETWORK_ZONE="${1#*=}"; shift ;;
        -r|--rhel)   need_value "$1" $#; RHEL_VERSION="$2"; shift 2 ;;
        --rhel=*)    RHEL_VERSION="${1#*=}"; shift ;;
        -h|--help)   usage; exit 0 ;;
        -*)          echo "ERROR: unknown option '$1'." >&2; usage >&2; exit 1 ;;
        *)           positional+=("$1"); shift ;;
    esac
done

# Positional form: <ENV> <NetworkZone> <RhelVersion>
[[ ${#positional[@]} -ge 1 ]] && ENVIRONMENT="${positional[0]}"
[[ ${#positional[@]} -ge 2 ]] && NETWORK_ZONE="${positional[1]}"
[[ ${#positional[@]} -ge 3 ]] && RHEL_VERSION="${positional[2]}"

ENVIRONMENT="${ENVIRONMENT^^}"
NETWORK_ZONE="${NETWORK_ZONE^^}"

log INFO "===== Nessus Agent deployment started on $(hostname) ====="
log INFO "Parameters: ENV=$ENVIRONMENT, NetworkZone=${NETWORK_ZONE:-<none>}, RhelVersion=${RHEL_VERSION:-<auto-detect>}"

case "$ENVIRONMENT" in
    INT|VAL|PROD) ;;
    *) exit_script 1 "Invalid ENV '$ENVIRONMENT'. Expected INT, VAL or PROD." ;;
esac

# NetworkZone is required for every environment (INT, VAL and PROD all have DMZ and DCF)
if [[ -z "$NETWORK_ZONE" ]]; then
    exit_script 1 "NetworkZone (DMZ|DCF) is required (ENV=$ENVIRONMENT)."
fi
case "$NETWORK_ZONE" in
    DMZ|DCF) ;;
    *) exit_script 1 "Invalid NetworkZone '$NETWORK_ZONE'. Expected DMZ or DCF." ;;
esac

# ---------------------------------------------------------------------------
# 1. Resolve Red Hat version -> package flavour (el7 / el8 / el9)
# ---------------------------------------------------------------------------
# Detect the OS major version (RHEL, CentOS, Rocky, AlmaLinux, Oracle Linux...)
detected_version=""
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    os_info="$(. /etc/os-release; echo "${ID:-} ${ID_LIKE:-}|${VERSION_ID:-}")"
    if [[ "${os_info%%|*}" =~ (rhel|centos|fedora|rocky|almalinux|ol) ]]; then
        detected_version="${os_info##*|}"
        detected_version="${detected_version%%.*}"
    else
        log WARN "This host does not look like a Red Hat family OS (${os_info%%|*}); version detection skipped."
    fi
fi

if [[ -z "$RHEL_VERSION" ]]; then
    if [[ "$detected_version" =~ ^[0-9]+$ ]]; then
        RHEL_VERSION="$detected_version"
        log INFO "Red Hat version not provided; detected major version $RHEL_VERSION from /etc/os-release."
    else
        RHEL_VERSION="$LATEST_RHEL_VERSION"
        log WARN "Red Hat version not provided and could not be detected; falling back to the latest version ($RHEL_VERSION)."
    fi
fi

RHEL_VERSION="${RHEL_VERSION%%.*}"   # accept "8.9" as "8"
if ! [[ "$RHEL_VERSION" =~ ^[0-9]+$ ]] || (( RHEL_VERSION < 7 )); then
    exit_script 1 "Invalid Red Hat version '$RHEL_VERSION'. Expected 7, 8, 9 or above."
fi

if (( RHEL_VERSION >= 9 )); then
    PKG_TAG="el9"      # 9 and above share the same package
else
    PKG_TAG="el${RHEL_VERSION}"
fi

if [[ -n "$detected_version" && "$detected_version" != "$RHEL_VERSION" ]]; then
    log WARN "Red Hat version given with -r ($RHEL_VERSION) differs from the version detected on this host ($detected_version)."
fi
log INFO "Red Hat version $RHEL_VERSION -> package flavour '$PKG_TAG'."

# ---------------------------------------------------------------------------
# 2. Resolve environment settings
# ---------------------------------------------------------------------------
case "$ENVIRONMENT-$NETWORK_ZONE" in
    INT-DCF)   srv="fr0-8ae2-i03.eu-v.airbus-v.corp"; port=443; key="" ;;
    INT-DMZ)   srv="frz-8ae2-i001.aivdmz.local";      port=443; key="" ;;
    VAL-DMZ)   srv="frz-8ae2-v002.aivdmz.local";      port=443; key="" ;;
    VAL-DCF)   srv="fr0-8ae2-v03.eu-v.airbus-v.corp"; port=443; key="" ;;
    PROD-DCF)  srv="fr0-8ae2-p09.eu.airbus.corp";     port=443; key="" ;;
    PROD-DMZ)  srv="frz-8ae2-p010.aidmz.local";       port=443; key="" ;;
    *)         exit_script 1 "No configuration found for ENV=$ENVIRONMENT / NetworkZone=$NETWORK_ZONE." ;;
esac

if [[ -z "$srv" || -z "$key" || "$srv" == "<"* || "$key" == "<"* ]]; then
    exit_script 1 "Server/key for $ENVIRONMENT-$NETWORK_ZONE is empty or still a placeholder. Fill it in the configuration table."
fi
grp="All,_NEW"
env_label="$ENVIRONMENT ($NETWORK_ZONE)"
log INFO "Target: $env_label -> $srv:$port, group(s): $grp"

# ---------------------------------------------------------------------------
# 3. Installer file check
# ---------------------------------------------------------------------------
arch="$(uname -m)"
mapfile -t rpm_candidates < <(
    find "$SCRIPT_DIR" -maxdepth 1 -type f -regextype posix-extended \
         -regex ".*/NessusAgent-.*-(el|es)${PKG_TAG#el}\.${arch}\.rpm" -printf '%f\n' | sort -V
)

if [[ ${#rpm_candidates[@]} -eq 0 ]]; then
    exit_script 1 "No installer matching 'NessusAgent-*-el${PKG_TAG#el}.${arch}.rpm' (or '-es${PKG_TAG#el}') found in $SCRIPT_DIR. Installation aborted."
fi

rpm_file_name="${rpm_candidates[-1]}"        # highest version
rpm_path="$SCRIPT_DIR/$rpm_file_name"
log INFO "Using installer: $rpm_path"

target_version=""
if [[ "$rpm_file_name" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
    target_version="${BASH_REMATCH[1]}"
fi
if [[ -z "$target_version" ]]; then
    exit_script 1 "Cannot determine target version from file name '$rpm_file_name'."
fi
log INFO "Target agent version: $target_version"

# ---------------------------------------------------------------------------
# 4. Installation check
# ---------------------------------------------------------------------------
already_installed=0
if installed_version="$(rpm -q --queryformat '%{VERSION}' "$PACKAGE_NAME" 2>/dev/null)"; then
    already_installed=1
    if [[ "$installed_version" == "$target_version"* ]]; then
        log INFO "Nessus Agent $installed_version is already installed (expected $target_version). Installation skipped."
    else
        log WARN "Nessus Agent is already installed but version is $installed_version (expected $target_version). Installation skipped (no upgrade)."
    fi
    log INFO "The service and the link status will still be verified."
else
    log INFO "Nessus Agent is not installed. Installation required."
fi

# Network connectivity test (non-blocking)
log INFO "Checking connectivity to $srv on port $port..."
if timeout 5 bash -c "exec 3<>/dev/tcp/$srv/$port" 2>/dev/null; then
    log INFO "Connectivity to $srv:$port OK."
else
    log WARN "Cannot reach $srv on port $port. Linking will probably fail."
fi

# ---------------------------------------------------------------------------
# 5. Installation (skipped when the agent is already installed)
# ---------------------------------------------------------------------------
if [[ $already_installed -eq 0 ]]; then
    log INFO "Installing Nessus Agent $target_version from $rpm_path ..."
    rpm_output="$(rpm -ivh "$rpm_path" 2>&1)" && rpm_exit=0 || rpm_exit=$?
    printf '%s\n' "$rpm_output" > "$RPM_LOG_FILE"
    log INFO "rpm exited with code $rpm_exit."

    if [[ $rpm_exit -ne 0 ]]; then
        # Error capture: write installer error code and the tail of the rpm output
        log ERROR "Installer error code: $rpm_exit"
        log ERROR "Last rpm output lines:"
        while IFS= read -r l; do echo "    | $l" >> "$LOG_FILE"; done < <(tail -n 20 "$RPM_LOG_FILE")
        exit_script 2 "Installation FAILED. rpm exit code: $rpm_exit."
    fi
fi

# Service start & verification (the RPM does not start the service by itself)
if [[ "$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)" != "active" ]]; then
    log INFO "Service '$SERVICE_NAME' is not running. Starting it..."
    systemctl enable --now "$SERVICE_NAME" >> "$LOG_FILE" 2>&1 || log WARN "systemctl enable --now $SERVICE_NAME returned an error."
    sleep 5
fi
service_state="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
if [[ "$service_state" != "active" ]]; then
    exit_script 2 "Service '$SERVICE_NAME' state: ${service_state:-not found}."
fi
log INFO "Service '$SERVICE_NAME' is running."

if [[ ! -x "$NESSUSCLI" ]]; then
    exit_script 2 "nessuscli not found at $NESSUSCLI."
fi

# ---------------------------------------------------------------------------
# 6. Link status verification and linking
# ---------------------------------------------------------------------------
# Queries the agent status; returns 0 only if the agent is really linked to a manager.
# ("Not linked to a manager" and "Linked to: None" both mean NOT linked.)
agent_is_linked() {
    invoke_nessuscli agent status
    if grep -qi "not linked" <<< "$CLI_OUT"; then return 1; fi
    if grep -Eqi 'Linked to:[[:space:]]*None' <<< "$CLI_OUT"; then return 1; fi
    grep -Eqi 'Link status:[[:space:]]*Connected|Linked to:[[:space:]]*[^[:space:]]' <<< "$CLI_OUT"
}

# The agent registers in the manager under this name: the server's own hostname
AGENT_NAME="$(hostname 2>/dev/null || true)"
if [[ -z "$AGENT_NAME" ]]; then
    AGENT_NAME="$(hostname -f 2>/dev/null || true)"
fi
if [[ -z "$AGENT_NAME" ]]; then
    exit_script 1 "Cannot determine the server hostname; the agent name for the manager would be undefined."
fi

LINK_VERIFY_ATTEMPTS=6
LINK_VERIFY_INTERVAL=5

log INFO "Querying agent link status (nessuscli agent status)..."
if agent_is_linked; then
    log INFO "Agent is already Linked/Connected. Skipping linking to avoid duplicate assets / Agent ID reset."
else
    log INFO "Agent is not linked. Linking to $srv:$port as '$AGENT_NAME' (group(s): $grp)..."
    invoke_nessuscli agent link "--key=$key" "--host=$srv" "--port=$port" "--groups=$grp" "--name=$AGENT_NAME"
    if [[ $CLI_EXIT -ne 0 ]]; then
        exit_script 3 "Linking FAILED (nessuscli exit code $CLI_EXIT). Output: $CLI_OUT"
    fi

    # Do not trust the exit code alone: confirm that the agent really shows as linked
    linked=0
    for ((attempt = 1; attempt <= LINK_VERIFY_ATTEMPTS; attempt++)); do
        sleep "$LINK_VERIFY_INTERVAL"
        if agent_is_linked; then linked=1; break; fi
        log INFO "Not linked yet (check $attempt/$LINK_VERIFY_ATTEMPTS)..."
    done
    if [[ $linked -ne 1 ]]; then
        exit_script 3 "Link command succeeded but the agent still shows as NOT linked. Check the key, the group names, the network/proxy and /opt/nessus_agent/var/nessus/logs/nessusd.messages. Status output: $CLI_OUT"
    fi
    log INFO "Agent linked successfully (verified with nessuscli agent status)."
fi

# ---------------------------------------------------------------------------
# 7. Lower resource priorities
# ---------------------------------------------------------------------------
for setting in "process_priority=low" "plugin_load_performance_mode=low" "scan_performance_mode=low"; do
    invoke_nessuscli fix --set "$setting"
    if [[ $CLI_EXIT -ne 0 ]]; then log WARN "Could not apply setting '$setting'."; fi
done

if [[ $already_installed -eq 1 ]]; then
    exit_script 0 "Nessus Agent $installed_version was already installed; service and link verified on $env_label."
fi
exit_script 0 "Successfully installed Nessus Agent v$target_version ($PKG_TAG) on $env_label as '$AGENT_NAME'. Group(s): $grp."
