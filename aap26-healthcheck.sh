#!/usr/bin/env bash
#
# aap26-healthcheck.sh
# Author: Magnus Glantz, sudo@redhat.com, 2026
#
# ---------------------------------------------------------------------------
# Pre-installation prerequisite validator and post-installation health check
# for containerized Ansible Automation Platform 2.6 nodes.
#
# Two modes:
#   --mode preinstall   (DEFAULT) Validates whether this system meets all
#                       documented prerequisites for AAP 2.6 containerized
#                       installation. Produces an executive readiness report.
#
#   --mode postinstall  Runs the original health check against an already-
#                       installed node (containers, secrets, APIs, logs).
#
# Containerized AAP 2.6 runs as ROOTLESS Podman under a dedicated user,
# managed by systemd user units (quadlets).
#
# Exit codes: 0 = no failures, 1 = one or more FAIL checks, 2 = bad args.
# ---------------------------------------------------------------------------

set -uo pipefail

# ========================= CONFIGURATION =====================================
MODE="preinstall"
NODETYPE=""
API_HOST="https://localhost"
LOG_LINES=200
VERBOSE=0
USE_COLOR=1
TOKEN=""
TOKEN_FILE=""
TOKEN_SOURCE=""
TOPOLOGY="growth"
HUB_SEED=0
BUNDLED=0
CLUSTER_NODES=""
INSTALL_DIR=""
INSTALL_USER=""

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

# Category tracking for executive summary
declare -a CAT_NAMES=()
declare -a CAT_PASS=()
declare -a CAT_WARN=()
declare -a CAT_FAIL=()
declare -a CAT_TOTAL=()
CURRENT_CAT=""
CURRENT_CAT_IDX=-1

# Remediation tracking
declare -a REMEDIATIONS=()
declare -a REMEDIATION_CATS=()
declare -a REMEDIATION_SEVS=()

# ========================= ARG PARSING =======================================
print_help() {
  cat <<'EOF'
aap26-healthcheck.sh — AAP 2.6 Containerized Pre-Install Validator & Health Check

Two modes of operation:

  PRE-INSTALL (default):  Validates system readiness for AAP 2.6 installation.
  POST-INSTALL:           Health check for an already-installed AAP 2.6 node.

Usage:
  ./aap26-healthcheck.sh --nodetype <type> [options]
  ./aap26-healthcheck.sh --mode postinstall --nodetype <type> [options]

Common options:
  --mode MODE         preinstall (default) or postinstall
  --nodetype TYPE     Required. One of:
                        controller | gateway | hub | eda | execution | all
  --verbose, -v       Show extra detail
  --no-color          Disable colored output
  --help, -h          Show this help

Pre-install options:
  --topology TYPE     growth (default) or enterprise
  --hub-seed          Indicates hub_seed_collections=true (raises RAM to 32GB with --bundled)
  --bundled           Offline/bundled install (raises /var/tmp to 3GB, /tmp to 10GB)
  --cluster-nodes H   Comma-separated peer hostnames to test connectivity
  --install-dir PATH  Installation directory to check (default: $HOME)
  --install-user USER Dedicated non-root install user (default: current user)

Post-install options:
  --api-host HOST     Base host for API probes (default: https://localhost)
  --token TOKEN       Bearer token for authenticated API calls
  --token-file FILE   Read the bearer token from FILE (first line)
  --log-lines N       Lines of container log to scan (default: 200)

  A token may also be supplied via the AAP_TOKEN environment variable.

Exit codes: 0 = no failures, 1 = one or more FAIL checks, 2 = bad arguments.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)      MODE="${2:-}"; shift 2 ;;
    --mode=*)    MODE="${1#*=}"; shift ;;
    --nodetype)  NODETYPE="${2:-}"; shift 2 ;;
    --nodetype=*) NODETYPE="${1#*=}"; shift ;;
    --topology)  TOPOLOGY="${2:-}"; shift 2 ;;
    --topology=*) TOPOLOGY="${1#*=}"; shift ;;
    --hub-seed)  HUB_SEED=1; shift ;;
    --bundled)   BUNDLED=1; shift ;;
    --cluster-nodes)   CLUSTER_NODES="${2:-}"; shift 2 ;;
    --cluster-nodes=*) CLUSTER_NODES="${1#*=}"; shift ;;
    --install-dir)   INSTALL_DIR="${2:-}"; shift 2 ;;
    --install-dir=*) INSTALL_DIR="${1#*=}"; shift ;;
    --install-user)   INSTALL_USER="${2:-}"; shift 2 ;;
    --install-user=*) INSTALL_USER="${1#*=}"; shift ;;
    --api-host)  API_HOST="${2:-}"; shift 2 ;;
    --api-host=*) API_HOST="${1#*=}"; shift ;;
    --token)     TOKEN="${2:-}"; TOKEN_SOURCE="cli"; shift 2 ;;
    --token=*)   TOKEN="${1#*=}"; TOKEN_SOURCE="cli"; shift ;;
    --token-file)   TOKEN_FILE="${2:-}"; shift 2 ;;
    --token-file=*) TOKEN_FILE="${1#*=}"; shift ;;
    --log-lines) LOG_LINES="${2:-}"; shift 2 ;;
    --log-lines=*) LOG_LINES="${1#*=}"; shift ;;
    -v|--verbose) VERBOSE=1; shift ;;
    --no-color)  USE_COLOR=0; shift ;;
    -h|--help)   print_help; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; echo "Try --help" >&2; exit 2 ;;
  esac
done

MODE="$(echo "${MODE}" | tr '[:upper:]' '[:lower:]')"
case "${MODE}" in
  preinstall|postinstall) ;;
  *) echo "ERROR: invalid --mode '${MODE}'. Valid: preinstall, postinstall" >&2; exit 2 ;;
esac

NODETYPE="$(echo "${NODETYPE}" | tr '[:upper:]' '[:lower:]')"
case "${NODETYPE}" in
  controller|gateway|hub|eda|execution|all) ;;
  "") echo "ERROR: --nodetype is required." >&2; echo "Try --help" >&2; exit 2 ;;
  *)  echo "ERROR: invalid --nodetype '${NODETYPE}'." >&2; echo "Valid: controller, gateway, hub, eda, execution, all" >&2; exit 2 ;;
esac

TOPOLOGY="$(echo "${TOPOLOGY}" | tr '[:upper:]' '[:lower:]')"
case "${TOPOLOGY}" in
  growth|enterprise) ;;
  *) echo "ERROR: invalid --topology '${TOPOLOGY}'. Valid: growth, enterprise" >&2; exit 2 ;;
esac

[[ -z "${INSTALL_DIR}" ]] && INSTALL_DIR="${HOME}"
[[ -z "${INSTALL_USER}" ]] && INSTALL_USER="$(id -un)"

# ========================= TOKEN RESOLUTION (postinstall) ====================
if [[ "${MODE}" == "postinstall" ]]; then
  if [[ -z "${TOKEN}" && -n "${TOKEN_FILE}" ]]; then
    if [[ -r "${TOKEN_FILE}" ]]; then
      TOKEN="$(sed -n '1p' "${TOKEN_FILE}" | tr -d '\r\n')"
      TOKEN_SOURCE="file"
    else
      echo "ERROR: --token-file '${TOKEN_FILE}' is not readable." >&2; exit 2
    fi
  fi
  if [[ -z "${TOKEN}" && -n "${AAP_TOKEN:-}" ]]; then
    TOKEN="${AAP_TOKEN}"
    TOKEN_SOURCE="env"
  fi
fi

AUTH_ARGS=()
if [[ -n "${TOKEN}" ]]; then
  AUTH_ARGS=(-H "Authorization: Bearer ${TOKEN}")
fi

# ========================= EXPECTED SECRETS (postinstall) ====================
SECRETS_DATABASE=(postgresql_admin_password)
SECRETS_GATEWAY=(gateway_secret_key gateway_db_password gateway_admin_password gateway_redis_url)
SECRETS_CONTROLLER=(controller_channels controller_resource_server controller_postgres controller_secret_key)
SECRETS_EDA=(eda_resource_server eda_secret_key eda_admin_password eda_db_password)
SECRETS_HUB=(hub_secret_key hub_collection_signing_passphrase hub_settings hub_database_fields hub_resource_server hub_container_signing_passphrase)

# ========================= OUTPUT HELPERS ====================================
if [[ "${USE_COLOR}" -eq 1 && -t 1 ]]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_BLU=$'\033[34m'; C_CYN=$'\033[36m'; C_BOLD=$'\033[1m'; C_RST=$'\033[0m'
  C_WHT=$'\033[37m'; C_DIM=$'\033[2m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_CYN=""
  C_BOLD=""; C_RST=""; C_WHT=""; C_DIM=""
fi

section() { printf '\n%s== %s ==%s\n' "${C_BOLD}${C_BLU}" "$1" "${C_RST}"; }

pass() {
  printf '  %s[ PASS ]%s %s\n' "${C_GRN}" "${C_RST}" "$1"
  PASS_COUNT=$((PASS_COUNT+1))
  [[ "${CURRENT_CAT_IDX}" -ge 0 ]] && CAT_PASS[CURRENT_CAT_IDX]=$((${CAT_PASS[CURRENT_CAT_IDX]}+1)) && CAT_TOTAL[CURRENT_CAT_IDX]=$((${CAT_TOTAL[CURRENT_CAT_IDX]}+1))
}

warn() {
  printf '  %s[ WARN ]%s %s\n' "${C_YEL}" "${C_RST}" "$1"
  WARN_COUNT=$((WARN_COUNT+1))
  [[ "${CURRENT_CAT_IDX}" -ge 0 ]] && CAT_WARN[CURRENT_CAT_IDX]=$((${CAT_WARN[CURRENT_CAT_IDX]}+1)) && CAT_TOTAL[CURRENT_CAT_IDX]=$((${CAT_TOTAL[CURRENT_CAT_IDX]}+1))
}

fail() {
  printf '  %s[ FAIL ]%s %s\n' "${C_RED}" "${C_RST}" "$1"
  FAIL_COUNT=$((FAIL_COUNT+1))
  [[ "${CURRENT_CAT_IDX}" -ge 0 ]] && CAT_FAIL[CURRENT_CAT_IDX]=$((${CAT_FAIL[CURRENT_CAT_IDX]}+1)) && CAT_TOTAL[CURRENT_CAT_IDX]=$((${CAT_TOTAL[CURRENT_CAT_IDX]}+1))
}

fail_with_remediation() {
  local msg="$1" remedy="$2"
  fail "${msg}"
  REMEDIATIONS+=("${remedy}")
  REMEDIATION_CATS+=("${CURRENT_CAT}")
  REMEDIATION_SEVS+=("FAIL")
}

warn_with_remediation() {
  local msg="$1" remedy="$2"
  warn "${msg}"
  REMEDIATIONS+=("${remedy}")
  REMEDIATION_CATS+=("${CURRENT_CAT}")
  REMEDIATION_SEVS+=("WARN")
}

info() { printf '  %s[ INFO ]%s %s\n' "${C_BLU}" "${C_RST}" "$1"; }
detail() { [[ "${VERBOSE}" -eq 1 ]] && printf '         %s\n' "$1"; return 0; }

have() { command -v "$1" >/dev/null 2>&1; }

category_start() {
  CURRENT_CAT="$1"
  CAT_NAMES+=("$1")
  CAT_PASS+=(0)
  CAT_WARN+=(0)
  CAT_FAIL+=(0)
  CAT_TOTAL+=(0)
  CURRENT_CAT_IDX=$(( ${#CAT_NAMES[@]} - 1 ))
  section "$1"
}

category_end() {
  CURRENT_CAT=""
  CURRENT_CAT_IDX=-1
}

# ========================= UTILITY FUNCTIONS =================================

# Get available disk space in GB for a path
avail_gb() {
  local path="$1"
  df -BG "${path}" 2>/dev/null | awk 'NR==2{gsub("G","",$4); print $4}'
}

# Get total disk space in GB for a path
total_gb() {
  local path="$1"
  df -BG "${path}" 2>/dev/null | awk 'NR==2{gsub("G","",$2); print $2}'
}

# Get filesystem type for a path
fs_type() {
  local path="$1"
  df -T "${path}" 2>/dev/null | awk 'NR==2{print $2}'
}

# Safely compare version strings: returns 0 if $1 >= $2
version_ge() {
  local v1="$1" v2="$2"
  [[ "$(printf '%s\n%s' "${v2}" "${v1}" | sort -V | head -n1)" == "${v2}" ]]
}

# ============================================================================
#  PRE-INSTALLATION VALIDATION FUNCTIONS
# ============================================================================

# ---------- Operating System ------------------------------------------------
preinstall_os() {
  category_start "Operating System"

  # Distribution check
  if [[ -f /etc/redhat-release ]]; then
    local release
    release="$(< /etc/redhat-release)"
    if echo "${release}" | grep -q "Red Hat Enterprise Linux"; then
      # Extract major.minor version
      local ver major minor
      ver="$(echo "${release}" | grep -oE '[0-9]+\.[0-9]+' | head -n1)"
      major="${ver%%.*}"
      minor="${ver##*.}"

      if [[ "${major}" == "9" ]]; then
        if [[ "${minor}" -ge 4 ]]; then
          pass "OS: ${release} (RHEL ${ver} supported)"
        else
          fail_with_remediation "OS: ${release} — RHEL 9.4+ required (found ${ver})" \
            "Upgrade to RHEL 9.4 or later: sudo dnf upgrade --releasever=9.4"
        fi
      elif [[ "${major}" == "10" ]]; then
        pass "OS: ${release} (RHEL ${ver} supported)"
      else
        fail_with_remediation "OS: ${release} — RHEL 9.4+ or RHEL 10.x required" \
          "Install RHEL 9.4+ or RHEL 10.x"
      fi
    else
      fail_with_remediation "OS: ${release} — Red Hat Enterprise Linux required" \
        "AAP 2.6 containerized requires RHEL 9.4+ or RHEL 10.x. Install a supported OS."
    fi
  elif [[ -f /etc/os-release ]]; then
    local name
    name="$(. /etc/os-release && echo "${NAME:-unknown}")"
    fail_with_remediation "OS: ${name} — Red Hat Enterprise Linux required" \
      "AAP 2.6 containerized requires RHEL 9.4+ or RHEL 10.x. Install a supported OS."
  else
    fail_with_remediation "Cannot determine OS — /etc/redhat-release not found" \
      "AAP 2.6 containerized requires RHEL 9.4+ or RHEL 10.x"
  fi

  # CPU Architecture
  local arch
  arch="$(uname -m 2>/dev/null)"
  case "${arch}" in
    x86_64|aarch64|s390x|ppc64le)
      pass "Architecture: ${arch} (supported)" ;;
    *)
      fail_with_remediation "Architecture: ${arch} — unsupported" \
        "Supported architectures: x86_64, aarch64, s390x (IBM Z), ppc64le (IBM Power)" ;;
  esac

  # Kernel info
  local kver
  kver="$(uname -r 2>/dev/null)"
  info "Kernel: ${kver}"

  category_end
}

# ---------- Hardware Resources ----------------------------------------------
preinstall_hardware() {
  category_start "Hardware Resources"

  # Total RAM
  local min_ram_mb=16384
  if [[ "${TOPOLOGY}" == "growth" && "${HUB_SEED}" -eq 1 && "${BUNDLED}" -eq 1 ]]; then
    min_ram_mb=32768
  fi
  local min_ram_gb=$((min_ram_mb / 1024))

  if [[ -r /proc/meminfo ]]; then
    local mem_kb mem_mb mem_gb
    mem_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
    mem_mb=$((mem_kb / 1024))
    mem_gb=$((mem_mb / 1024))

    if [[ "${mem_mb}" -ge "${min_ram_mb}" ]]; then
      pass "Total RAM: ${mem_gb} GB (minimum: ${min_ram_gb} GB)"
    elif [[ "${mem_mb}" -ge $((min_ram_mb * 7 / 8)) ]]; then
      warn "Total RAM: ${mem_gb} GB — close to minimum ${min_ram_gb} GB (${mem_mb} MB detected)"
    else
      fail_with_remediation "Total RAM: ${mem_gb} GB — below minimum ${min_ram_gb} GB required" \
        "Add RAM to reach at least ${min_ram_gb} GB. Current: ${mem_mb} MB."
    fi
  else
    warn "Cannot read /proc/meminfo — RAM check skipped"
  fi

  # CPU Cores
  if have nproc; then
    local cores
    cores="$(nproc)"
    if [[ "${cores}" -ge 4 ]]; then
      pass "CPU cores: ${cores} (minimum: 4)"
    elif [[ "${cores}" -ge 3 ]]; then
      warn "CPU cores: ${cores} — below minimum 4, may impact performance"
    else
      fail_with_remediation "CPU cores: ${cores} — minimum 4 required" \
        "Provision a VM with at least 4 CPU cores"
    fi
  else
    warn "nproc not available — CPU core check skipped"
  fi

  # Total disk space on install directory
  if [[ -d "${INSTALL_DIR}" ]]; then
    local total_disk
    total_disk="$(total_gb "${INSTALL_DIR}")"
    if [[ -n "${total_disk}" ]]; then
      if [[ "${total_disk}" -ge 60 ]]; then
        pass "Disk space (${INSTALL_DIR}): ${total_disk} GB total (minimum: 60 GB)"
      elif [[ "${total_disk}" -ge 50 ]]; then
        warn "Disk space (${INSTALL_DIR}): ${total_disk} GB total — close to minimum 60 GB"
      else
        fail_with_remediation "Disk space (${INSTALL_DIR}): ${total_disk} GB total — minimum 60 GB required" \
          "Expand disk to at least 60 GB for the installation directory"
      fi
    fi
  else
    warn "Install directory '${INSTALL_DIR}' does not exist — disk space check skipped"
  fi

  # Disk IOPS
  if have fio; then
    info "fio available — running 4K random read IOPS test (5s)..."
    local iops_raw iops
    iops_raw="$(fio --name=iops_test --rw=randread --bs=4k --direct=1 --runtime=5 \
      --time_based --size=128m --numjobs=1 --group_reporting \
      --directory="${INSTALL_DIR}" --output-format=terse 2>/dev/null | cut -d';' -f8)"
    iops="${iops_raw%%.*}"
    if [[ -n "${iops}" && "${iops}" -gt 0 ]]; then
      if [[ "${iops}" -ge 3000 ]]; then
        pass "Disk IOPS: ${iops} (minimum: 3000)"
      elif [[ "${iops}" -ge 1500 ]]; then
        warn "Disk IOPS: ${iops} — below recommended 3000, may impact database performance"
      else
        fail_with_remediation "Disk IOPS: ${iops} — below minimum 3000 required" \
          "Use faster storage (SSD recommended) with at least 3000 IOPS"
      fi
    else
      warn "fio test did not return valid IOPS — verify disk performance manually"
    fi
  else
    warn_with_remediation "Disk IOPS: cannot measure (fio not installed)" \
      "Install fio to verify >= 3000 IOPS: sudo dnf install -y fio"
  fi

  category_end
}

# ---------- Network & Connectivity ------------------------------------------
preinstall_network() {
  category_start "Network & Connectivity"

  # FQDN Hostname
  local hn fqdn
  hn="$(hostnamectl --static 2>/dev/null || hostname 2>/dev/null)"
  fqdn="$(hostname -f 2>/dev/null)"

  if [[ -z "${hn}" ]]; then
    fail_with_remediation "Cannot determine system hostname" \
      "Set hostname: sudo hostnamectl set-hostname <fqdn>"
  elif [[ "${hn}" =~ ^[0-9.]+$ || "${hn}" == *:* ]]; then
    fail_with_remediation "Hostname '${hn}' is an IP address — AAP requires an FQDN" \
      "Set FQDN hostname: sudo hostnamectl set-hostname host.example.com"
  elif [[ "${hn}" != *.* || "${hn}" == localhost* ]]; then
    fail_with_remediation "Hostname '${hn}' is not fully qualified — AAP requires an FQDN" \
      "Set FQDN hostname: sudo hostnamectl set-hostname host.example.com"
  elif [[ "${hn}" == *_* ]]; then
    fail_with_remediation "Hostname '${hn}' contains underscore — incompatible with Skopeo/container tooling" \
      "Set hostname without underscores: sudo hostnamectl set-hostname host.example.com"
  else
    pass "Hostname is an FQDN: ${hn}"
  fi

  # FQDN resolution
  if [[ -n "${fqdn}" && "${fqdn}" == *.* && "${fqdn}" != localhost* ]]; then
    if have getent && getent hosts "${fqdn}" >/dev/null 2>&1; then
      pass "Hostname '${fqdn}' resolves via DNS/hosts"
    else
      warn_with_remediation "Hostname '${fqdn}' does not resolve" \
        "Add entry to /etc/hosts or configure DNS: echo '<IP> ${fqdn}' | sudo tee -a /etc/hosts"
    fi
  fi

  # NTP synchronization
  local ntp_ok=0
  if have chronyc; then
    local leap
    leap="$(chronyc tracking 2>/dev/null | awk '/Leap status/{print $NF}')"
    if [[ "${leap}" == "Normal" ]]; then
      pass "NTP synchronized (chrony, leap status: Normal)"
      ntp_ok=1
    elif [[ -n "${leap}" ]]; then
      warn_with_remediation "NTP status: chrony leap='${leap}' — may not be synchronized" \
        "Verify chrony: sudo systemctl enable --now chronyd && chronyc sources"
    fi
  fi
  if [[ "${ntp_ok}" -eq 0 ]] && have timedatectl; then
    local synced
    synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
    if [[ "${synced}" == "yes" ]]; then
      pass "NTP synchronized (timedatectl)"
      ntp_ok=1
    fi
  fi
  if [[ "${ntp_ok}" -eq 0 ]]; then
    if have systemctl; then
      if systemctl is-active chronyd >/dev/null 2>&1; then
        warn "chronyd is active but sync status unclear — verify with 'chronyc sources'"
      elif systemctl is-active ntpd >/dev/null 2>&1; then
        warn "ntpd is active but sync status unclear — verify with 'ntpstat'"
      else
        fail_with_remediation "No NTP service running — AAP requires NTP on all nodes" \
          "Enable chrony: sudo dnf install -y chrony && sudo systemctl enable --now chronyd"
      fi
    fi
  fi

  # Firewall ports
  if have firewall-cmd; then
    local -a required_ports=()
    case "${NODETYPE}" in
      gateway)    required_ports=(22 80 443 8443) ;;
      controller) required_ports=(22 80 443 8443 27199) ;;
      hub)        required_ports=(22 80 443 8444) ;;
      eda)        required_ports=(22 80 443 8445) ;;
      execution)  required_ports=(22 443 27199) ;;
      all)        required_ports=(22 80 443 5432 6379 8443 8444 8445 27199) ;;
    esac

    if firewall-cmd --state >/dev/null 2>&1; then
      local allowed_ports
      allowed_ports="$(firewall-cmd --list-ports 2>/dev/null) $(firewall-cmd --list-services 2>/dev/null)"
      local port
      for port in "${required_ports[@]}"; do
        if firewall-cmd --query-port="${port}/tcp" >/dev/null 2>&1; then
          pass "Firewall: port ${port}/tcp open"
        elif [[ "${port}" == "22" ]] && { firewall-cmd --query-service=ssh >/dev/null 2>&1 || \
             echo "${allowed_ports}" | grep -q "ssh"; }; then
          pass "Firewall: port ${port}/tcp open (via ssh service)"
        else
          fail_with_remediation "Firewall: port ${port}/tcp not open" \
            "sudo firewall-cmd --permanent --add-port=${port}/tcp && sudo firewall-cmd --reload"
        fi
      done
    else
      info "firewalld not running — firewall port checks skipped (verify manually if using iptables/nftables)"
    fi
  else
    info "firewall-cmd not available — firewall port checks skipped"
  fi

  # Container registry reachability (online install only)
  if [[ "${BUNDLED}" -eq 0 ]]; then
    if have curl; then
      local reg_code
      reg_code="$(curl -sk -o /dev/null -m 10 -w '%{http_code}' 'https://registry.redhat.io/v2/' 2>/dev/null)"
      if [[ -n "${reg_code}" && "${reg_code}" != "000" ]]; then
        pass "Container registry reachable: registry.redhat.io (HTTP ${reg_code})"
      else
        fail_with_remediation "Container registry unreachable: registry.redhat.io" \
          "Ensure outbound HTTPS (443) to registry.redhat.io is allowed through firewall/proxy"
      fi

      # SSO endpoint
      local sso_code
      sso_code="$(curl -sk -o /dev/null -m 10 -w '%{http_code}' 'https://sso.redhat.com/' 2>/dev/null)"
      if [[ -n "${sso_code}" && "${sso_code}" != "000" ]]; then
        pass "Red Hat SSO reachable: sso.redhat.com (HTTP ${sso_code})"
      else
        warn_with_remediation "Red Hat SSO unreachable: sso.redhat.com" \
          "Ensure outbound HTTPS to sso.redhat.com:443 is allowed"
      fi

      # Automation hub content
      local cat_code
      cat_code="$(curl -sk -o /dev/null -m 10 -w '%{http_code}' 'https://catalog.redhat.com/' 2>/dev/null)"
      if [[ -n "${cat_code}" && "${cat_code}" != "000" ]]; then
        pass "Red Hat Catalog reachable: catalog.redhat.com (HTTP ${cat_code})"
      else
        warn_with_remediation "Red Hat Catalog unreachable: catalog.redhat.com" \
          "Ensure outbound HTTPS to catalog.redhat.com:443 is allowed"
      fi
    else
      warn "curl not available — registry reachability checks skipped"
    fi
  else
    info "Bundled install — skipping registry reachability checks"
  fi

  # Internet connectivity (online only)
  if [[ "${BUNDLED}" -eq 0 ]]; then
    if have curl; then
      local inet_code
      inet_code="$(curl -sk -o /dev/null -m 10 -w '%{http_code}' 'https://access.redhat.com/' 2>/dev/null)"
      if [[ -n "${inet_code}" && "${inet_code}" != "000" ]]; then
        pass "Internet access: access.redhat.com reachable"
      else
        fail_with_remediation "Internet access: access.redhat.com unreachable" \
          "Online installation requires internet access. Use --bundled for offline install."
      fi
    fi
  fi

  category_end
}

# ---------- Security (SELinux) ----------------------------------------------
preinstall_security() {
  category_start "Security (SELinux)"

  if ! have getenforce; then
    fail_with_remediation "getenforce not found — SELinux userspace tooling missing" \
      "Install SELinux tools: sudo dnf install -y policycoreutils"
    category_end
    return
  fi

  local mode
  mode="$(getenforce 2>/dev/null)"
  case "${mode}" in
    Enforcing)  pass "SELinux runtime mode: Enforcing (required)" ;;
    Permissive) warn_with_remediation "SELinux runtime mode: Permissive — Enforcing recommended" \
                  "Enable enforcing: sudo setenforce 1 && sudo sed -i 's/^SELINUX=.*/SELINUX=enforcing/' /etc/selinux/config" ;;
    Disabled)   fail_with_remediation "SELinux runtime mode: Disabled — container isolation requires SELinux" \
                  "Enable SELinux: edit /etc/selinux/config to SELINUX=enforcing, then reboot with touch /.autorelabel" ;;
    *)          warn "SELinux runtime mode: unknown (${mode:-none})" ;;
  esac

  # Persistent config
  if [[ -r /etc/selinux/config ]]; then
    local cfg
    cfg="$(awk -F= '/^[[:space:]]*SELINUX=/{print $2}' /etc/selinux/config 2>/dev/null | tr -d '[:space:]')"
    if [[ -n "${cfg}" ]]; then
      if [[ "${cfg}" == "enforcing" ]]; then
        pass "SELinux persistent config: enforcing (survives reboot)"
      elif [[ "${mode}" == "Enforcing" && "${cfg}" != "enforcing" ]]; then
        warn_with_remediation "SELinux persistent config: ${cfg} — will revert on reboot" \
          "sudo sed -i 's/^SELINUX=.*/SELINUX=enforcing/' /etc/selinux/config"
      fi
    fi
  fi

  # Policy type
  if have sestatus; then
    local pol
    pol="$(sestatus 2>/dev/null | awk -F: '/Loaded policy name/{gsub(/^[ \t]+/,"",$2);print $2}')"
    [[ -z "${pol}" ]] && pol="$(sestatus 2>/dev/null | awk -F: '/Policy from config file/{gsub(/^[ \t]+/,"",$2);print $2}')"
    if [[ "${pol}" == "targeted" ]]; then
      pass "SELinux policy: targeted"
    elif [[ -n "${pol}" ]]; then
      warn "SELinux policy: ${pol} (expected 'targeted')"
    fi
  fi

  # container-selinux
  if have rpm; then
    if rpm -q container-selinux >/dev/null 2>&1; then
      pass "container-selinux installed ($(rpm -q --qf '%{VERSION}-%{RELEASE}' container-selinux 2>/dev/null))"
    else
      fail_with_remediation "container-selinux not installed — required for rootless Podman labeling" \
        "sudo dnf install -y container-selinux"
    fi
  fi

  # FIPS mode (informational)
  if [[ -r /proc/sys/crypto/fips_enabled ]]; then
    local fips
    fips="$(< /proc/sys/crypto/fips_enabled)"
    if [[ "${fips}" == "1" ]]; then
      info "FIPS mode: enabled"
    else
      info "FIPS mode: disabled"
    fi
  fi

  category_end
}

# ---------- Users & Permissions ---------------------------------------------
preinstall_users() {
  category_start "Users & Permissions"

  local target_user="${INSTALL_USER}"
  local target_uid
  target_uid="$(id -u "${target_user}" 2>/dev/null)"

  if [[ -z "${target_uid}" ]]; then
    fail_with_remediation "Install user '${target_user}' does not exist" \
      "Create user: sudo useradd -m ${target_user}"
    category_end
    return
  fi

  # Non-root check
  if [[ "${target_uid}" -eq 0 ]]; then
    warn "Install user '${target_user}' is root — containerized AAP should use a dedicated non-root user"
  else
    pass "Install user '${target_user}' is non-root (UID ${target_uid})"
  fi

  # Home directory
  local target_home
  target_home="$(eval echo "~${target_user}" 2>/dev/null)"
  if [[ -d "${target_home}" ]]; then
    pass "Home directory exists: ${target_home}"
  else
    fail_with_remediation "Home directory '${target_home}' does not exist for user '${target_user}'" \
      "Create home: sudo mkhomedir_helper ${target_user}"
  fi

  # Sudo access
  if [[ "$(id -un)" == "${target_user}" ]]; then
    if sudo -n true 2>/dev/null; then
      pass "User '${target_user}' has passwordless sudo"
    elif sudo -v 2>/dev/null; then
      warn "User '${target_user}' has sudo but requires password — passwordless recommended for installer"
    else
      fail_with_remediation "User '${target_user}' does not have sudo access" \
        "Grant sudo: echo '${target_user} ALL=(ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/${target_user}"
    fi
  else
    info "Not running as install user '${target_user}' — sudo check skipped (run as that user to validate)"
  fi

  # Systemd lingering
  if have loginctl; then
    local linger
    linger="$(loginctl show-user "${target_user}" -p Linger --value 2>/dev/null)"
    if [[ "${linger}" == "yes" ]]; then
      pass "Systemd lingering enabled for '${target_user}'"
    elif [[ -f "/var/lib/systemd/linger/${target_user}" ]]; then
      pass "Systemd lingering enabled for '${target_user}' (linger file exists)"
    else
      fail_with_remediation "Systemd lingering not enabled for '${target_user}' — rootless containers need this" \
        "sudo loginctl enable-linger ${target_user}"
    fi
  else
    warn "loginctl not available — cannot verify systemd lingering"
  fi

  # subuid/subgid mapping (required for rootless Podman)
  if [[ -r /etc/subuid ]]; then
    if grep -q "^${target_user}:" /etc/subuid 2>/dev/null; then
      pass "subuid mapping exists for '${target_user}'"
    else
      fail_with_remediation "No subuid mapping for '${target_user}' — rootless Podman requires subordinate UID ranges" \
        "sudo usermod --add-subuids 100000-165535 ${target_user}"
    fi
  else
    warn "/etc/subuid not readable — subuid check skipped"
  fi

  if [[ -r /etc/subgid ]]; then
    if grep -q "^${target_user}:" /etc/subgid 2>/dev/null; then
      pass "subgid mapping exists for '${target_user}'"
    else
      fail_with_remediation "No subgid mapping for '${target_user}' — rootless Podman requires subordinate GID ranges" \
        "sudo usermod --add-subgids 100000-165535 ${target_user}"
    fi
  else
    warn "/etc/subgid not readable — subgid check skipped"
  fi

  # SSH keys (for multi-node installations)
  if [[ -n "${CLUSTER_NODES}" ]]; then
    local has_key=0
    for kf in "${target_home}/.ssh/id_rsa" "${target_home}/.ssh/id_ed25519" "${target_home}/.ssh/id_ecdsa"; do
      [[ -f "${kf}" ]] && has_key=1 && break
    done
    if [[ "${has_key}" -eq 1 ]]; then
      pass "SSH private key found for user '${target_user}'"
    else
      warn_with_remediation "No SSH key found for '${target_user}' — required for multi-node installation" \
        "Generate key: ssh-keygen -t ed25519 -f ${target_home}/.ssh/id_ed25519 -N ''"
    fi
  fi

  category_end
}

# ---------- Packages & Repositories ----------------------------------------
preinstall_packages() {
  category_start "Packages & Repositories"

  # Subscription manager
  if have subscription-manager; then
    local sm_identity
    sm_identity="$(sudo subscription-manager identity 2>/dev/null)"
    if [[ $? -eq 0 && -n "${sm_identity}" ]]; then
      pass "System registered with Red Hat Subscription Management"
    else
      # Try without sudo
      sm_identity="$(subscription-manager identity 2>/dev/null)"
      if [[ $? -eq 0 && -n "${sm_identity}" ]]; then
        pass "System registered with Red Hat Subscription Management"
      else
        fail_with_remediation "System not registered with Red Hat Subscription Management" \
          "sudo subscription-manager register --username <user> --password <pass>"
      fi
    fi
  else
    warn "subscription-manager not found — cannot verify registration"
  fi

  # Required repositories
  if have dnf; then
    local repos
    repos="$(dnf repolist --enabled 2>/dev/null)"
    if echo "${repos}" | grep -qiE 'baseos|base-os'; then
      pass "RHEL BaseOS repository enabled"
    else
      fail_with_remediation "RHEL BaseOS repository not enabled" \
        "sudo subscription-manager repos --enable rhel-9-for-x86_64-baseos-rpms"
    fi
    if echo "${repos}" | grep -qiE 'appstream|app-stream'; then
      pass "RHEL AppStream repository enabled"
    else
      fail_with_remediation "RHEL AppStream repository not enabled" \
        "sudo subscription-manager repos --enable rhel-9-for-x86_64-appstream-rpms"
    fi
  else
    warn "dnf not available — repository check skipped"
  fi

  # Podman
  if have podman; then
    local pv
    pv="$(podman version --format '{{.Client.Version}}' 2>/dev/null || podman --version 2>/dev/null | awk '{print $NF}')"
    if [[ -n "${pv}" ]]; then
      if version_ge "${pv}" "4.0"; then
        pass "Podman installed: ${pv} (>= 4.0 required)"
      else
        fail_with_remediation "Podman version ${pv} — version 4.0+ required" \
          "sudo dnf install -y podman"
      fi
    else
      pass "Podman installed (version unknown)"
    fi
  elif have rpm && rpm -q podman >/dev/null 2>&1; then
    local pv
    pv="$(rpm -q --qf '%{VERSION}' podman 2>/dev/null)"
    if version_ge "${pv}" "4.0"; then
      pass "Podman installed: ${pv} (RPM, >= 4.0)"
    else
      fail_with_remediation "Podman version ${pv} — version 4.0+ required" \
        "sudo dnf update -y podman"
    fi
  else
    fail_with_remediation "Podman not installed — required for containerized AAP" \
      "sudo dnf install -y podman"
  fi

  # ansible-core
  if have ansible; then
    local av
    av="$(ansible --version 2>/dev/null | head -n1)"
    pass "ansible-core available: ${av}"
  elif have rpm && rpm -q ansible-core >/dev/null 2>&1; then
    pass "ansible-core installed: $(rpm -q ansible-core 2>/dev/null)"
  elif have dnf; then
    if dnf list available ansible-core 2>/dev/null | grep -q ansible-core; then
      pass "ansible-core available in repositories (not yet installed)"
    else
      warn_with_remediation "ansible-core not found in enabled repositories" \
        "Ensure RHEL AppStream is enabled: sudo subscription-manager repos --enable rhel-9-for-x86_64-appstream-rpms"
    fi
  else
    warn "Cannot verify ansible-core availability"
  fi

  # Container registry login (online only)
  if [[ "${BUNDLED}" -eq 0 ]] && have podman; then
    local login_user
    login_user="$(podman login --get-login registry.redhat.io 2>/dev/null)"
    if [[ -n "${login_user}" && "${login_user}" != "Error"* ]]; then
      pass "Container registry login configured: registry.redhat.io (${login_user})"
    else
      warn_with_remediation "Not logged into registry.redhat.io — required for online install" \
        "podman login registry.redhat.io"
    fi
  fi

  # Additional required packages
  local pkg_list=()
  if ! have ss; then pkg_list+=(iproute); fi
  if ! have curl; then pkg_list+=(curl); fi

  local p
  for p in "${pkg_list[@]}"; do
    fail_with_remediation "Required package not installed: ${p}" \
      "sudo dnf install -y ${p}"
  done

  if [[ ${#pkg_list[@]} -eq 0 ]]; then
    pass "Core utilities present (ss, curl)"
  fi

  category_end
}

# ---------- Storage ---------------------------------------------------------
preinstall_storage() {
  category_start "Storage"

  # Overall available disk space
  if [[ -d "${INSTALL_DIR}" ]]; then
    local avail
    avail="$(avail_gb "${INSTALL_DIR}")"
    if [[ -n "${avail}" ]]; then
      if [[ "${avail}" -ge 15 ]]; then
        pass "Install directory available space: ${avail} GB (minimum: 15 GB)"
      elif [[ "${avail}" -ge 12 ]]; then
        warn "Install directory available space: ${avail} GB — close to 15 GB minimum"
      else
        fail_with_remediation "Install directory available space: ${avail} GB — 15 GB minimum required" \
          "Free disk space or expand the partition at ${INSTALL_DIR}"
      fi
    fi
  fi

  # /var/tmp space
  if [[ -d /var/tmp ]]; then
    local vartmp_avail vartmp_min=1
    [[ "${BUNDLED}" -eq 1 ]] && vartmp_min=3
    vartmp_avail="$(avail_gb /var/tmp)"
    if [[ -n "${vartmp_avail}" ]]; then
      if [[ "${vartmp_avail}" -ge "${vartmp_min}" ]]; then
        pass "/var/tmp available space: ${vartmp_avail} GB (minimum: ${vartmp_min} GB)"
      else
        warn_with_remediation "/var/tmp available space: ${vartmp_avail} GB — ${vartmp_min} GB recommended" \
          "Free space in /var/tmp or expand the partition"
      fi
    fi
  fi

  # /tmp space (bundled only)
  if [[ "${BUNDLED}" -eq 1 && -d /tmp ]]; then
    local tmp_avail
    tmp_avail="$(avail_gb /tmp)"
    if [[ -n "${tmp_avail}" ]]; then
      if [[ "${tmp_avail}" -ge 10 ]]; then
        pass "/tmp available space: ${tmp_avail} GB (minimum: 10 GB for bundled)"
      elif [[ "${tmp_avail}" -ge 7 ]]; then
        warn "/tmp available space: ${tmp_avail} GB — 10 GB recommended for bundled install"
      else
        fail_with_remediation "/tmp available space: ${tmp_avail} GB — 10 GB required for bundled install" \
          "Free space in /tmp or mount a larger tmpfs"
      fi
    fi
  fi

  # NFS detection for home directory
  if [[ -d "${INSTALL_DIR}" ]]; then
    local fstype
    fstype="$(fs_type "${INSTALL_DIR}")"
    if [[ -n "${fstype}" ]]; then
      if [[ "${fstype}" == "nfs" || "${fstype}" == "nfs4" ]]; then
        warn_with_remediation "Install directory (${INSTALL_DIR}) is on NFS (${fstype}) — Podman does not support container images on NFS" \
          "Set Podman storage backend outside NFS: mkdir /opt/podman-storage && podman system reset && edit storage.conf"
      elif [[ "${fstype}" == "xfs" || "${fstype}" == "ext4" || "${fstype}" == "ext3" ]]; then
        pass "Filesystem type: ${fstype} (supports SELinux labels)"
      else
        info "Filesystem type: ${fstype} — verify SELinux xattr support"
      fi
    fi
  fi

  # Disk usage on key paths
  local paths=(/ /var "${INSTALL_DIR}")
  local seen="" p
  for p in "${paths[@]}"; do
    [[ -d "${p}" ]] || continue
    local realp
    realp="$(df -P "${p}" 2>/dev/null | awk 'NR==2{print $6}')"
    case " ${seen} " in *" ${realp} "*) continue ;; esac
    seen="${seen} ${realp}"
    local usep
    usep="$(df -P "${p}" 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}')"
    [[ -z "${usep}" ]] && continue
    if [[ "${usep}" -ge 90 ]]; then
      fail_with_remediation "Disk ${p} is ${usep}% full — may block installation" \
        "Free disk space on ${p}"
    elif [[ "${usep}" -ge 80 ]]; then
      warn "Disk ${p} is ${usep}% full"
    else
      pass "Disk ${p} at ${usep}% utilization"
    fi
  done

  category_end
}

# ---------- Cluster Readiness (optional) ------------------------------------
preinstall_cluster() {
  if [[ -z "${CLUSTER_NODES}" ]]; then
    return
  fi

  category_start "Cluster Readiness"

  IFS=',' read -ra PEERS <<< "${CLUSTER_NODES}"

  local peer
  for peer in "${PEERS[@]}"; do
    peer="$(echo "${peer}" | tr -d '[:space:]')"
    [[ -z "${peer}" ]] && continue

    # DNS resolution
    if have getent; then
      if getent hosts "${peer}" >/dev/null 2>&1; then
        pass "Peer '${peer}' resolves via DNS/hosts"
      else
        fail_with_remediation "Peer '${peer}' does not resolve" \
          "Add DNS record or /etc/hosts entry for '${peer}'"
      fi
    fi

    # SSH connectivity
    if have ssh; then
      if timeout 5 ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 \
           -o BatchMode=yes "${INSTALL_USER}@${peer}" true 2>/dev/null; then
        pass "SSH to '${peer}' as '${INSTALL_USER}' succeeded"
      else
        warn_with_remediation "SSH to '${peer}' as '${INSTALL_USER}' failed" \
          "Configure SSH key auth: ssh-copy-id ${INSTALL_USER}@${peer}"
      fi
    fi

    # Port connectivity (key ports)
    local -a test_ports=()
    case "${NODETYPE}" in
      controller|all) test_ports=(22 443 27199) ;;
      gateway)        test_ports=(22 443) ;;
      hub)            test_ports=(22 443) ;;
      eda)            test_ports=(22 443) ;;
      execution)      test_ports=(22 27199) ;;
    esac

    local tp
    for tp in "${test_ports[@]}"; do
      if timeout 3 bash -c "echo >/dev/tcp/${peer}/${tp}" 2>/dev/null; then
        pass "Port ${tp}/tcp reachable on '${peer}'"
      else
        warn "Port ${tp}/tcp not reachable on '${peer}' (may not be open yet)"
      fi
    done
  done

  category_end
}

# ---------- Executive Summary -----------------------------------------------
preinstall_summary() {
  local total=$((PASS_COUNT + WARN_COUNT + FAIL_COUNT))
  local score=100
  [[ "${FAIL_COUNT}" -gt 0 ]] && score=$((score - FAIL_COUNT * 10))
  [[ "${WARN_COUNT}" -gt 0 ]] && score=$((score - WARN_COUNT * 2))
  [[ "${score}" -lt 0 ]] && score=0

  printf '\n'
  printf '%s================================================================================\n' "${C_BOLD}"
  printf '  EXECUTIVE SUMMARY%s\n' "${C_RST}"
  printf '%s================================================================================%s\n' "${C_BOLD}" "${C_RST}"

  # Readiness score
  local score_color="${C_GRN}"
  if [[ "${score}" -lt 60 ]]; then score_color="${C_RED}"
  elif [[ "${score}" -lt 80 ]]; then score_color="${C_YEL}"
  fi
  printf '\n  Readiness Score: %s%s%d/100%s\n' "${C_BOLD}" "${score_color}" "${score}" "${C_RST}"

  # Category breakdown
  printf '\n  %sCategory Breakdown:%s\n' "${C_BOLD}" "${C_RST}"
  local i
  for i in "${!CAT_NAMES[@]}"; do
    local name="${CAT_NAMES[i]}"
    local cp="${CAT_PASS[i]}" cw="${CAT_WARN[i]}" cf="${CAT_FAIL[i]}" ct="${CAT_TOTAL[i]}"
    local status="${C_GRN}PASS${C_RST}" details=""

    if [[ "${cf}" -gt 0 ]]; then
      status="${C_RED}FAIL${C_RST}"
      details="${cp}/${ct} passed, ${cf} FAIL"
      [[ "${cw}" -gt 0 ]] && details="${details}, ${cw} WARN"
    elif [[ "${cw}" -gt 0 ]]; then
      status="${C_YEL}WARN${C_RST}"
      details="${cp}/${ct} passed, ${cw} WARN"
    else
      details="${cp}/${ct} passed"
    fi

    # Pad category name
    local padded
    padded="$(printf '%-30s' "${name}")"
    printf '    %s %s  (%s)\n' "${padded}" "${status}" "${details}"
  done

  # Blockers
  local blocker_count=0
  for i in "${!REMEDIATION_SEVS[@]}"; do
    [[ "${REMEDIATION_SEVS[i]}" == "FAIL" ]] && blocker_count=$((blocker_count + 1))
  done

  if [[ "${blocker_count}" -gt 0 ]]; then
    printf '\n  %s%sBLOCKERS (must fix before installation):%s\n' "${C_BOLD}" "${C_RED}" "${C_RST}"
    local n=1
    for i in "${!REMEDIATION_SEVS[@]}"; do
      if [[ "${REMEDIATION_SEVS[i]}" == "FAIL" ]]; then
        printf '    %d. [%s] %s\n' "${n}" "${REMEDIATION_CATS[i]}" "${REMEDIATIONS[i]}"
        n=$((n + 1))
      fi
    done
  fi

  # Warnings with remediation
  local warn_remed_count=0
  for i in "${!REMEDIATION_SEVS[@]}"; do
    [[ "${REMEDIATION_SEVS[i]}" == "WARN" ]] && warn_remed_count=$((warn_remed_count + 1))
  done

  if [[ "${warn_remed_count}" -gt 0 ]]; then
    printf '\n  %s%sWARNINGS (recommended to address):%s\n' "${C_BOLD}" "${C_YEL}" "${C_RST}"
    local n=1
    for i in "${!REMEDIATION_SEVS[@]}"; do
      if [[ "${REMEDIATION_SEVS[i]}" == "WARN" ]]; then
        printf '    %d. [%s] %s\n' "${n}" "${REMEDIATION_CATS[i]}" "${REMEDIATIONS[i]}"
        n=$((n + 1))
      fi
    done
  fi

  # Totals
  printf '\n  %sPASS: %d%s   %sWARN: %d%s   %sFAIL: %d%s   Total checks: %d\n' \
    "${C_GRN}" "${PASS_COUNT}" "${C_RST}" \
    "${C_YEL}" "${WARN_COUNT}" "${C_RST}" \
    "${C_RED}" "${FAIL_COUNT}" "${C_RST}" \
    "${total}"

  # Verdict
  printf '\n'
  if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    printf '  %s%sVERDICT: NOT READY — %d blocker(s) must be resolved before installation%s\n' \
      "${C_BOLD}" "${C_RED}" "${FAIL_COUNT}" "${C_RST}"
  elif [[ "${WARN_COUNT}" -gt 0 ]]; then
    printf '  %s%sVERDICT: READY WITH WARNINGS — installation can proceed, review warnings%s\n' \
      "${C_BOLD}" "${C_YEL}" "${C_RST}"
  else
    printf '  %s%sVERDICT: READY — all prerequisites met, proceed with installation%s\n' \
      "${C_BOLD}" "${C_GRN}" "${C_RST}"
  fi

  printf '%s================================================================================\n%s' "${C_BOLD}" "${C_RST}"
}

# ============================================================================
#  POST-INSTALLATION HEALTH CHECK FUNCTIONS (preserved from original)
# ============================================================================

find_container() {
  podman ps --format '{{.Names}}' 2>/dev/null | grep -E "$1" | head -n1
}

find_containers() {
  podman ps --format '{{.Names}}' 2>/dev/null | grep -E "$1"
}

exec_in() {
  local c="$1"; shift
  podman exec "${c}" "$@" 2>/dev/null
}

http_code() {
  curl -sk -o /dev/null -m 10 "${AUTH_ARGS[@]}" -w '%{http_code}' "$1" 2>/dev/null
}

check_prerequisites() {
  section "Prerequisites"

  if ! have rpm; then
    warn "rpm unavailable — verifying required commands directly instead of RPMs"
    local missing=0 cmd
    for cmd in ss curl podman; do
      if have "${cmd}"; then pass "Command present: ${cmd}"
      else fail "Required command missing: ${cmd}"; missing=$((missing+1)); fi
    done
    if [[ "${missing}" -gt 0 ]]; then
      printf '\n  %sAborting: required tooling is missing.%s\n' "${C_RED}${C_BOLD}" "${C_RST}"
      postinstall_summary; exit 1
    fi
    return
  fi

  local missing=0

  if rpm -q iproute >/dev/null 2>&1; then
    pass "RPM installed: $(rpm -q iproute 2>/dev/null | head -n1) (provides ss)"
  elif rpm -q iproute2 >/dev/null 2>&1; then
    pass "RPM installed: $(rpm -q iproute2 2>/dev/null | head -n1) (provides ss)"
  else
    fail "Required RPM not installed: iproute (provides 'ss')"; missing=$((missing+1))
  fi

  local pkg
  for pkg in curl podman; do
    if rpm -q "${pkg}" >/dev/null 2>&1; then
      pass "RPM installed: $(rpm -q "${pkg}" 2>/dev/null | head -n1)"
    else
      fail "Required RPM not installed: ${pkg}"; missing=$((missing+1))
    fi
  done

  if [[ "${missing}" -gt 0 ]]; then
    printf '\n  %sAborting: install the missing RPM(s) before running.%s\n' "${C_RED}${C_BOLD}" "${C_RST}"
    postinstall_summary; exit 1
  fi
}

preflight() {
  section "Preflight"

  if ! have podman; then
    fail "podman not found in PATH — cannot inspect containerized AAP."
    postinstall_summary; exit 1
  fi
  local pv; pv="$(podman version --format '{{.Client.Version}}' 2>/dev/null || echo '?')"
  pass "podman present (client ${pv})"

  if [[ "$(id -u)" -eq 0 ]]; then
    warn "Running as root. Containerized AAP is usually rootless under the install user — make sure that's intended."
  else
    pass "Running as non-root user '$(id -un)' (expected for rootless install)"
  fi

  if [[ -z "${XDG_RUNTIME_DIR:-}" ]]; then
    warn "XDG_RUNTIME_DIR is not set — 'systemctl --user' and rootless podman may misbehave. Use a real login session (e.g. 'su - <user>' or 'machinectl shell')."
  else
    detail "XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR}"
  fi

  if ! podman info >/dev/null 2>&1; then
    fail "'podman info' failed — Podman engine not reachable for this user."
  else
    local rootless; rootless="$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null || echo '?')"
    pass "Podman engine reachable (rootless=${rootless})"
  fi

  if [[ -n "${TOKEN}" ]]; then
    info "API auth: bearer token supplied (source: ${TOKEN_SOURCE})"
    [[ "${TOKEN_SOURCE}" == "cli" ]] && warn "Token passed on the command line is visible in 'ps' / shell history — prefer --token-file or \$AAP_TOKEN."
  else
    info "API auth: none — authenticated endpoints will report as auth-required, not failures."
  fi
}

check_selinux() {
  section "SELinux"

  if ! have getenforce; then
    fail "getenforce not found — SELinux userspace tooling missing. Containerized AAP requires SELinux enabled (Enforcing)."
    return
  fi

  local mode; mode="$(getenforce 2>/dev/null)"
  case "${mode}" in
    Enforcing)  pass "Runtime mode: Enforcing" ;;
    Permissive) warn "Runtime mode: Permissive (supported but not recommended — denials are logged, not blocked)" ;;
    Disabled)   fail "Runtime mode: Disabled — unsupported for AAP; container labeling/isolation is off" ;;
    *)          warn "Runtime mode: unknown (${mode:-none})" ;;
  esac

  if [[ -r /etc/selinux/config ]]; then
    local cfg; cfg="$(awk -F= '/^[[:space:]]*SELINUX=/{print $2}' /etc/selinux/config 2>/dev/null | tr -d '[:space:]')"
    if [[ -n "${cfg}" ]]; then
      detail "Persistent setting: SELINUX=${cfg} (/etc/selinux/config)"
      if [[ "${mode}" == "Enforcing" && "${cfg}" != "enforcing" ]]; then
        warn "Runtime is Enforcing but config has SELINUX=${cfg} — mode will revert to '${cfg}' on reboot"
      elif [[ "${mode}" == "Disabled" && "${cfg}" == "enforcing" ]]; then
        warn "Config requests enforcing but runtime is Disabled — a relabel + reboot is needed to re-enable"
      fi
    fi
  fi

  if have sestatus; then
    local pol
    pol="$(sestatus 2>/dev/null | awk -F: '/Loaded policy name/{gsub(/^[ \t]+/,"",$2);print $2}')"
    [[ -z "${pol}" ]] && pol="$(sestatus 2>/dev/null | awk -F: '/Policy from config file/{gsub(/^[ \t]+/,"",$2);print $2}')"
    if [[ "${pol}" == "targeted" ]]; then pass "Loaded policy: targeted"
    elif [[ -n "${pol}" ]]; then warn "Loaded policy: ${pol} (expected 'targeted')"
    fi
  fi

  if have rpm; then
    if rpm -q container-selinux >/dev/null 2>&1; then
      pass "container-selinux installed ($(rpm -q --qf '%{VERSION}-%{RELEASE}' container-selinux 2>/dev/null))"
    else
      fail "container-selinux not installed — Podman cannot apply container_t / volume labels correctly"
    fi
  fi

  if [[ "${mode}" != "Disabled" ]]; then
    local sample plabel
    sample="$(podman ps --format '{{.Names}}' 2>/dev/null | grep -viE 'receptor' | head -n1)"
    if [[ -n "${sample}" ]]; then
      plabel="$(podman inspect --format '{{.ProcessLabel}}' "${sample}" 2>/dev/null)"
      if echo "${plabel}" | grep -q 'container_t'; then
        pass "Containers confined (sample '${sample}': type $(echo "${plabel}" | cut -d: -f3))"
      elif echo "${plabel}" | grep -qiE 'spc_t|unconfined'; then
        warn "Container '${sample}' label '${plabel}' is privileged/unconfined — verify this is intended"
      elif [[ -z "${plabel}" ]]; then
        warn "Container '${sample}' has no SELinux process label — labeling may be disabled"
      else
        info "Container '${sample}' process label: ${plabel}"
      fi
    fi
  fi

  scan_selinux_denials
}

scan_selinux_denials() {
  local denials="" src="" readable=0

  if have ausearch && { [[ -r /var/log/audit/audit.log ]] || [[ "$(id -u)" -eq 0 ]]; }; then
    readable=1; src="audit log"
    denials="$(ausearch -m AVC,USER_AVC,SELINUX_ERR -ts today 2>/dev/null | grep -iE 'denied' || true)"
  elif have journalctl && journalctl -n0 >/dev/null 2>&1; then
    readable=1; src="journal"
    denials="$(journalctl --since today 2>/dev/null | grep -iE 'avc:[[:space:]]*denied|SELinux is preventing' || true)"
  fi

  if [[ "${readable}" -eq 0 ]]; then
    info "Denial scan skipped — no read access to audit log/journal (run as root, or join the audit/systemd-journal group)."
    return
  fi

  if [[ -n "${denials}" ]]; then
    local count; count="$(echo "${denials}" | grep -c .)"
    warn "${count} recent SELinux denial(s) today (${src}) — investigate: ausearch -m AVC -ts today | audit2why"
    [[ "${VERBOSE}" -eq 1 ]] && echo "${denials}" | tail -n 5 | while read -r l; do detail "${l}"; done
  else
    pass "No SELinux denials recorded today (${src})"
  fi
}

check_hostname() {
  section "Hostname (FQDN)"

  local static fqdn hn
  static="$(hostnamectl --static 2>/dev/null)"
  [[ -z "${static}" ]] && static="$(hostname 2>/dev/null)"
  fqdn="$(hostname -f 2>/dev/null)"
  hn="${static}"

  if [[ -z "${hn}" ]]; then
    fail "Could not determine the system hostname"
    return
  fi

  local is_fqdn=0
  if [[ "${hn}" =~ ^[0-9.]+$ || "${hn}" == *:* ]]; then
    fail "Hostname '${hn}' is an IP address — AAP requires an FQDN"
  elif [[ "${hn}" != *.* || "${hn}" == localhost* ]]; then
    fail "Hostname '${hn}' is not fully qualified — AAP requires an FQDN (e.g. host.example.com)"
  else
    pass "System hostname is an FQDN: ${hn}"
    is_fqdn=1
  fi

  if [[ -z "${fqdn}" ]]; then
    warn "'hostname -f' returned nothing — FQDN cannot be resolved (check /etc/hosts and DNS)"
  elif [[ "${fqdn}" != *.* || "${fqdn}" == localhost* ]]; then
    warn "'hostname -f' is not an FQDN ('${fqdn}') — check /etc/hosts and DNS"
  else
    [[ "${fqdn}" != "${hn}" ]] && detail "static='${hn}', hostname -f='${fqdn}'"
  fi

  if have getent && [[ "${is_fqdn}" -eq 1 ]]; then
    if getent hosts "${hn}" >/dev/null 2>&1; then
      pass "Hostname '${hn}' resolves"
    else
      warn "Hostname '${hn}' does not resolve via getent — AAP nodes must be resolvable across the cluster"
    fi
  fi
}

common_checks() {
  check_hostname

  section "System resources"

  if have free; then
    local mem; mem="$(free -m | awk '/^Mem:/{printf "%d", $7}')"
    if [[ -n "${mem}" && "${mem}" -lt 1024 ]]; then
      fail "Low available memory: ${mem} MB free"
    else
      pass "Available memory: ${mem} MB"
    fi
  fi

  if [[ -r /proc/loadavg ]]; then
    local la cores; la="$(awk '{print $1}' /proc/loadavg)"
    cores="$(nproc 2>/dev/null || echo 1)"
    info "Load average (1m): ${la} over ${cores} core(s)"
  fi

  local graphroot; graphroot="$(podman info --format '{{.Store.GraphRoot}}' 2>/dev/null)"
  local paths=(/ /var "${HOME}")
  [[ -n "${graphroot}" ]] && paths+=("${graphroot}")
  local seen=""
  for p in "${paths[@]}"; do
    [[ -d "${p}" ]] || continue
    case " ${seen} " in *" ${p} "*) continue ;; esac
    seen="${seen} ${p}"
    local usep; usep="$(df -P "${p}" 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}')"
    [[ -z "${usep}" ]] && continue
    if   [[ "${usep}" -ge 90 ]]; then fail "Disk ${p} is ${usep}% full"
    elif [[ "${usep}" -ge 80 ]]; then warn "Disk ${p} is ${usep}% full"
    else pass "Disk ${p} at ${usep}%"
    fi
  done

  check_selinux

  section "Systemd user units (AAP quadlets)"
  if have systemctl; then
    local failed
    failed="$(systemctl --user --failed --no-legend 2>/dev/null | awk '{print $1}')"
    if [[ -n "${failed}" ]]; then
      fail "Failed systemd --user units detected:"
      while read -r u; do [[ -n "${u}" ]] && printf '           - %s\n' "${u}"; done <<< "${failed}"
    else
      pass "No failed systemd --user units"
    fi
    if [[ "${VERBOSE}" -eq 1 ]]; then
      detail "AAP-related units:"
      systemctl --user list-units --type=service --no-legend 2>/dev/null \
        | grep -iE 'automation|receptor|postgres|redis|pulp|gateway|eda' \
        | while read -r line; do detail "  ${line}"; done
    fi
  else
    info "systemctl not available; skipping unit check"
  fi

  section "Containers"
  local total running
  total="$(podman ps -a --format '{{.Names}}' 2>/dev/null | grep -c . || true)"
  running="$(podman ps    --format '{{.Names}}' 2>/dev/null | grep -c . || true)"
  if [[ "${total}" -eq 0 ]]; then
    fail "No containers found at all — is this node provisioned?"
  else
    info "${running}/${total} containers running"
  fi

  local stopped
  stopped="$(podman ps -a --filter 'status=exited' --filter 'status=created' \
              --format '{{.Names}} ({{.Status}})' 2>/dev/null)"
  if [[ -n "${stopped}" ]]; then
    while read -r line; do [[ -n "${line}" ]] && fail "Not running: ${line}"; done <<< "${stopped}"
  else
    [[ "${total}" -gt 0 ]] && pass "No exited/created (stopped) containers"
  fi

  local unhealthy
  unhealthy="$(podman ps --format '{{.Names}} {{.Status}}' 2>/dev/null | grep -i 'unhealthy' || true)"
  if [[ -n "${unhealthy}" ]]; then
    while read -r line; do [[ -n "${line}" ]] && fail "Unhealthy: ${line}"; done <<< "${unhealthy}"
  else
    pass "No containers reporting (unhealthy)"
  fi

  while read -r name; do
    [[ -z "${name}" ]] && continue
    local rc; rc="$(podman inspect --format '{{.RestartCount}}' "${name}" 2>/dev/null || echo 0)"
    [[ -z "${rc}" ]] && rc=0
    if [[ "${rc}" -ge 5 ]]; then warn "${name} has restarted ${rc} times (possible crash loop)"; fi
  done <<< "$(podman ps --format '{{.Names}}' 2>/dev/null)"

  if [[ "${VERBOSE}" -eq 1 ]]; then
    detail "Full container list:"
    podman ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' 2>/dev/null \
      | while read -r line; do detail "  ${line}"; done
  fi

  section "Podman secrets"
  if podman secret ls >/dev/null 2>&1; then
    local total_secrets
    total_secrets="$(podman secret ls --format '{{.Name}}' 2>/dev/null | grep -c . || true)"
    info "${total_secrets} podman secret(s) defined for this user"
    [[ "${VERBOSE}" -eq 1 ]] && podman secret ls --format '{{.Name}}' 2>/dev/null \
      | while read -r s; do detail "  ${s}"; done
    validate_secrets
  else
    fail "Cannot enumerate podman secrets for this user — secret validation skipped"
  fi

  scan_logs_common
}

validate_secrets() {
  local -a expected=()
  case "${NODETYPE}" in
    gateway)    expected=("${SECRETS_DATABASE[@]}" "${SECRETS_GATEWAY[@]}") ;;
    controller) expected=("${SECRETS_DATABASE[@]}" "${SECRETS_CONTROLLER[@]}") ;;
    hub)        expected=("${SECRETS_DATABASE[@]}" "${SECRETS_HUB[@]}") ;;
    eda)        expected=("${SECRETS_DATABASE[@]}" "${SECRETS_EDA[@]}") ;;
    execution)
      info "Execution nodes carry no application secrets (Receptor uses TLS certs) — no podman secrets to validate."
      return ;;
    all)        expected=("${SECRETS_DATABASE[@]}" "${SECRETS_GATEWAY[@]}" \
                          "${SECRETS_CONTROLLER[@]}" "${SECRETS_EDA[@]}" "${SECRETS_HUB[@]}") ;;
  esac

  local s missing=0
  for s in "${expected[@]}"; do
    if podman secret exists "${s}" >/dev/null 2>&1; then
      pass "Secret present: ${s}"
    else
      fail "Secret MISSING: ${s} ('podman secret exists ${s}' returned non-zero)"
      missing=$((missing+1))
    fi
  done
  [[ "${missing}" -eq 0 && "${#expected[@]}" -gt 0 ]] \
    && info "All ${#expected[@]} expected secret(s) for nodetype '${NODETYPE}' are present"
}

scan_logs_common() {
  section "Log error scan (last ${LOG_LINES} lines/container)"
  local pattern='error|critical|traceback|fatal|invalidtoken|connection refused|could not connect'
  local any=0
  while read -r c; do
    [[ -z "${c}" ]] && continue
    local hits
    hits="$(podman logs --tail "${LOG_LINES}" "${c}" 2>&1 | grep -icE "${pattern}" || true)"
    if [[ "${hits}" -gt 0 ]]; then
      any=1
      warn "${c}: ${hits} error-like line(s) in recent logs"
      if [[ "${VERBOSE}" -eq 1 ]]; then
        podman logs --tail "${LOG_LINES}" "${c}" 2>&1 | grep -iE "${pattern}" | tail -n 5 \
          | while read -r l; do detail "  ${l}"; done
      fi
    fi
  done <<< "$(find_containers 'automation|gateway|controller|pulp|hub|receptor|postgres|redis|eda')"
  [[ "${any}" -eq 0 ]] && pass "No error-like log lines found in recent output"
}

check_redis() {
  local c; c="$(find_container 'redis')"
  if [[ -z "${c}" ]]; then
    warn "No Redis container found locally (may be remote/shared)"
    return
  fi
  pass "Redis container present (${c})"
}

check_postgres() {
  local c; c="$(find_container 'postgres')"
  if [[ -z "${c}" ]]; then
    info "No local PostgreSQL container — database is likely external/managed. Verify connectivity from app logs."
    return
  fi
  if exec_in "${c}" pg_isready >/dev/null 2>&1; then
    pass "PostgreSQL (${c}) accepting connections"
    if [[ "${VERBOSE}" -eq 1 ]]; then
      local conns
      conns="$(exec_in "${c}" psql -tAc 'SELECT count(*) FROM pg_stat_activity;' 2>/dev/null)"
      [[ -n "${conns}" ]] && detail "Active backends: ${conns}"
    fi
  else
    fail "PostgreSQL (${c}) not ready (pg_isready failed)"
  fi
}

check_receptor() {
  local c; c="$(find_container 'receptor')"
  if [[ -z "${c}" ]]; then
    fail "No receptor container found"
    return
  fi
  pass "Receptor container present (${c})"
}

probe_api() {
  local label="$1" url="$2"
  local code; code="$(http_code "${url}")"
  if [[ -z "${code}" || "${code}" == "000" ]]; then
    fail "${label} unreachable (${url})"
  elif [[ "${code}" =~ ^(200|301|302)$ ]]; then
    pass "${label} responding (HTTP ${code})"
  elif [[ "${code}" =~ ^(401|403)$ ]]; then
    if [[ -n "${TOKEN}" ]]; then
      warn "${label} returned HTTP ${code} despite token — token may be invalid, expired, or lack scope (${url})"
    else
      pass "${label} responding (HTTP ${code}; auth required — pass --token to authenticate)"
    fi
  else
    warn "${label} returned HTTP ${code} (${url})"
  fi
}

port_listening() {
  local p="$1"
  ss -tln 2>/dev/null | awk 'NR>1{print $4}' | grep -qE "[:.]${p}\$"
}

check_listen() {
  local sev="$1"; shift
  local p
  for p in "$@"; do
    if port_listening "${p}"; then
      pass "Listening on ${p}/tcp"
    elif [[ "${sev}" == "fail" ]]; then
      fail "Not listening on ${p}/tcp (expected for nodetype '${NODETYPE}')"
    else
      warn "Not listening on ${p}/tcp (expected for nodetype '${NODETYPE}'; may be disabled in config)"
    fi
  done
}

check_infra_port() {
  local cpat="$1" port="$2" label="$3"
  local c; c="$(find_container "${cpat}")"
  if [[ -z "${c}" ]]; then
    info "${label} (${port}/tcp): no local ${cpat} container — external/remote, not checked here"
    return
  fi
  if port_listening "${port}"; then
    pass "${label} listening on ${port}/tcp (${c})"
  else
    warn "${label} container present (${c}) but ${port}/tcp not host-listening (may bind pod-internally)"
  fi
}

check_ports() {
  section "Network listeners (Table 4)"

  if ! have ss; then
    warn "ss (iproute2) not available — cannot validate listening ports"
    return
  fi

  case "${NODETYPE}" in
    gateway)    check_listen fail 443 8446 ;;
    controller) check_listen fail 8443;  check_listen warn 8080 ;;
    hub)        check_listen fail 8444;  check_listen warn 8081 ;;
    eda)        check_listen fail 8445;  check_listen warn 8082 ;;
    execution)  info "No listener ports validated for execution nodes." ;;
    all)        check_listen fail 443 8443 8444 8445 8446
                check_listen warn 8080 8081 8082 ;;
  esac

  case "${NODETYPE}" in
    gateway|controller|hub|eda|all) check_infra_port postgres 5432 "PostgreSQL" ;;
  esac

  case "${NODETYPE}" in
    gateway|eda|all)
      check_infra_port redis 6379 "Redis"
      local rc; rc="$(find_container redis)"
      if [[ -n "${rc}" ]]; then
        if port_listening 16379; then pass "Redis cluster bus listening on 16379/tcp (clustered)"
        else info "Redis cluster bus 16379/tcp not listening — single-node (non-clustered) Redis"
        fi
      fi
      ;;
  esac
}

check_gateway() {
  section "Gateway role checks"

  local gw; gw="$(find_container 'gateway' | grep -viE 'proxy|envoy' | head -n1)"
  [[ -z "${gw}" ]] && gw="$(find_container 'gateway')"
  if [[ -n "${gw}" ]]; then pass "Gateway container present (${gw})"
  else fail "No gateway container found"
  fi

  local envoy; envoy="$(find_containers 'gateway|envoy|proxy' | grep -iE 'proxy|envoy' | head -n1)"
  if [[ -n "${envoy}" ]]; then
    pass "Gateway proxy/Envoy container present (${envoy})"
  else
    warn "No Envoy/proxy container matched"
  fi

  probe_api "Gateway API" "${API_HOST}/api/gateway/v1/"
  probe_api "Platform login page" "${API_HOST}/"

  if [[ -n "${gw}" ]]; then
    local ft
    ft="$(podman logs --tail "${LOG_LINES}" "${gw}" 2>&1 | grep -ciE 'invalidtoken|fernet|decrypt' || true)"
    if [[ "${ft}" -gt 0 ]]; then
      fail "Gateway log shows ${ft} Fernet/InvalidToken line(s) — likely secret-key mismatch across nodes. Verify *_secret_key vars and podman secrets match."
    else
      pass "No Fernet/InvalidToken signatures in gateway log"
    fi
  fi

  check_redis
  check_postgres
}

check_controller() {
  section "Controller role checks"

  local web task
  web="$(find_containers 'controller' | grep -iE 'web' | head -n1)"
  task="$(find_containers 'controller' | grep -iE 'task' | head -n1)"
  [[ -n "${web}"  ]] && pass "Controller web container present (${web})"   || warn "No controller web container matched (naming may differ)"
  [[ -n "${task}" ]] && pass "Controller task container present (${task})" || warn "No controller task container matched (naming may differ)"
  if [[ -z "${web}" && -z "${task}" ]]; then
    local anyc; anyc="$(find_container 'controller|awx')"
    [[ -n "${anyc}" ]] && info "Found controller-ish container: ${anyc}" || fail "No controller containers found"
  fi

  probe_api "Controller API ping" "${API_HOST}/api/controller/v2/ping/"
  local ping_json
  ping_json="$(curl -sk -m 10 "${AUTH_ARGS[@]}" "${API_HOST}/api/controller/v2/ping/" 2>/dev/null)"
  if [[ -n "${ping_json}" ]]; then
    if echo "${ping_json}" | grep -qi '"ha"'; then
      detail "Ping payload received"
      [[ "${VERBOSE}" -eq 1 ]] && echo "${ping_json}" | sed 's/^/         /'
    fi
  fi

  if [[ -n "${task}" ]]; then
    if podman logs --tail "${LOG_LINES}" "${task}" 2>&1 | grep -qiE 'dispatcher|scheduler|running'; then
      pass "Controller task container shows dispatcher/scheduler activity"
    else
      warn "No recent dispatcher/scheduler activity in task logs (may just be idle)"
    fi
  fi

  probe_api "Controller metrics endpoint" "${API_HOST}/api/controller/v2/metrics/"

  check_redis
  check_postgres
  check_receptor
}

check_hub() {
  section "Automation Hub role checks"

  local pulp_api pulp_content pulp_worker
  pulp_api="$(find_containers 'hub|pulp' | grep -iE 'api' | head -n1)"
  pulp_content="$(find_containers 'hub|pulp' | grep -iE 'content' | head -n1)"
  pulp_worker="$(find_containers 'hub|pulp' | grep -iE 'worker' | head -n1)"
  [[ -n "${pulp_api}"     ]] && pass "Hub/Pulp API container present (${pulp_api})"         || warn "No Pulp API container matched"
  [[ -n "${pulp_content}" ]] && pass "Hub/Pulp content container present (${pulp_content})" || warn "No Pulp content container matched"
  [[ -n "${pulp_worker}"  ]] && pass "Hub/Pulp worker container present (${pulp_worker})"   || warn "No Pulp worker container matched"
  if [[ -z "${pulp_api}${pulp_content}${pulp_worker}" ]]; then
    local anyh; anyh="$(find_container 'hub|pulp|galaxy')"
    [[ -n "${anyh}" ]] && info "Found hub-ish container: ${anyh}" || fail "No Automation Hub containers found"
  fi

  probe_api "Hub status API" "${API_HOST}/api/galaxy/pulp/api/v3/status/"
  local status_json
  status_json="$(curl -sk -m 10 "${AUTH_ARGS[@]}" "${API_HOST}/api/galaxy/pulp/api/v3/status/" 2>/dev/null)"
  if [[ -n "${status_json}" ]] && have python3; then
    local dbconn workers
    dbconn="$(echo "${status_json}" | python3 -c 'import sys,json
try:
  d=json.load(sys.stdin); print(d.get("database_connection",{}).get("connected"))
except Exception: print("")' 2>/dev/null)"
    workers="$(echo "${status_json}" | python3 -c 'import sys,json
try:
  d=json.load(sys.stdin); print(len(d.get("online_workers",[])))
except Exception: print("")' 2>/dev/null)"
    [[ "${dbconn}" == "True" ]] && pass "Pulp reports database connected" || { [[ -n "${dbconn}" ]] && fail "Pulp reports database NOT connected"; }
    if [[ -n "${workers}" ]]; then
      if [[ "${workers}" -gt 0 ]]; then pass "Pulp reports ${workers} online worker(s)"
      else fail "Pulp reports 0 online workers (content tasks will hang)"
      fi
    fi
  fi

  local graphroot; graphroot="$(podman info --format '{{.Store.GraphRoot}}' 2>/dev/null)"
  detail "Confirm artifact storage volume has headroom (often a dedicated mount)."

  check_redis
  check_postgres
}

check_execution() {
  section "Execution node role checks"

  check_receptor

  local ee_count
  ee_count="$(podman images --format '{{.Repository}}' 2>/dev/null | grep -ciE 'ee-|execution-environment|automation-ee' || true)"
  if [[ "${ee_count}" -gt 0 ]]; then
    pass "${ee_count} execution environment image(s) present"
    [[ "${VERBOSE}" -eq 1 ]] && podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
      | grep -iE 'ee-|execution-environment|automation-ee' | while read -r i; do detail "  ${i}"; done
  else
    warn "No execution environment images detected — jobs may pull on first run, or images aren't pre-seeded"
  fi

  local strays
  strays="$(find_containers 'gateway|controller-web|controller-task|pulp|hub' || true)"
  if [[ -n "${strays}" ]]; then
    warn "Found service containers that don't belong on a pure execution node:"
    echo "${strays}" | while read -r s; do [[ -n "${s}" ]] && printf '           - %s\n' "${s}"; done
  else
    pass "No misplaced control-plane containers on this execution node"
  fi

  info "Execution nodes reach the control plane over the receptor mesh — confirm this node appears in the controller's instance list."
}

check_eda() {
  section "EDA (Event-Driven Ansible) role checks"

  local api worker
  api="$(find_containers 'eda' | grep -iE 'api|server|web' | head -n1)"
  worker="$(find_containers 'eda' | grep -iE 'worker|activation|scheduler|daphne' | head -n1)"
  [[ -n "${api}"    ]] && pass "EDA API/server container present (${api})"   || warn "No EDA API/server container matched"
  [[ -n "${worker}" ]] && pass "EDA worker/scheduler container present (${worker})" || warn "No EDA worker container matched"
  if [[ -z "${api}${worker}" ]]; then
    local anye; anye="$(find_container 'eda')"
    [[ -n "${anye}" ]] && info "Found EDA-ish container: ${anye}" || fail "No EDA containers found"
  fi

  probe_api "EDA API" "${API_HOST}/api/eda/v1/"

  check_redis
  check_postgres
}

postinstall_summary() {
  section "Summary"
  printf '  %sPASS: %d%s   %sWARN: %d%s   %sFAIL: %d%s\n' \
    "${C_GRN}" "${PASS_COUNT}" "${C_RST}" \
    "${C_YEL}" "${WARN_COUNT}" "${C_RST}" \
    "${C_RED}" "${FAIL_COUNT}" "${C_RST}"
  if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    printf '\n  %sNode type %s: health check found failures.%s\n' "${C_RED}${C_BOLD}" "${NODETYPE}" "${C_RST}"
  elif [[ "${WARN_COUNT}" -gt 0 ]]; then
    printf '\n  %sNode type %s: healthy with warnings.%s\n' "${C_YEL}${C_BOLD}" "${NODETYPE}" "${C_RST}"
  else
    printf '\n  %sNode type %s: all checks passed.%s\n' "${C_GRN}${C_BOLD}" "${NODETYPE}" "${C_RST}"
  fi
}

# ============================================================================
#  MAIN
# ============================================================================

case "${MODE}" in
  preinstall)
    printf '%s================================================================================\n' "${C_BOLD}"
    printf '  AAP 2.6 PRE-INSTALLATION READINESS REPORT%s\n' "${C_RST}"
    printf '%s================================================================================%s\n' "${C_BOLD}" "${C_RST}"
    printf '  Host:      %s\n' "$(hostname -f 2>/dev/null || hostname)"
    printf '  Date:      %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
    printf '  Mode:      Pre-Installation Validation\n'
    printf '  Node Type: %s | Topology: %s\n' "${NODETYPE}" "${TOPOLOGY}"
    [[ "${HUB_SEED}" -eq 1 ]] && printf '  Hub Seed:  enabled (32 GB RAM required)\n'
    [[ "${BUNDLED}" -eq 1 ]] && printf '  Install:   bundled (offline)\n' || printf '  Install:   online\n'
    [[ -n "${CLUSTER_NODES}" ]] && printf '  Peers:     %s\n' "${CLUSTER_NODES}"
    printf '%s================================================================================%s\n' "${C_BOLD}" "${C_RST}"

    preinstall_os
    preinstall_hardware
    preinstall_network
    preinstall_security
    preinstall_users
    preinstall_packages
    preinstall_storage
    preinstall_cluster
    preinstall_summary
    ;;

  postinstall)
    printf '%sAAP 2.6 Containerized Health Check%s\n' "${C_BOLD}" "${C_RST}"
    printf 'Node type: %s   Host: %s   %s\n' "${NODETYPE}" "$(hostname -f 2>/dev/null || hostname)" "$(date '+%Y-%m-%d %H:%M:%S %Z')"

    check_prerequisites
    preflight
    common_checks
    check_ports

    case "${NODETYPE}" in
      gateway)    check_gateway ;;
      controller) check_controller ;;
      hub)        check_hub ;;
      eda)        check_eda ;;
      execution)  check_execution ;;
      all)        check_gateway; check_controller; check_eda; check_hub; check_execution ;;
    esac

    postinstall_summary
    ;;
esac

[[ "${FAIL_COUNT}" -gt 0 ]] && exit 1 || exit 0
