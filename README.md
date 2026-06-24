# AAP 2.6 Containerized Pre-Install Validator & Health Check

`aap26-healthcheck.sh` is a dual-mode tool for **Red Hat Ansible Automation Platform
2.6 Containerized** nodes:

1. **Pre-Installation Validation** (default) — checks whether the target RHEL
   system meets all documented prerequisites for a successful AAP 2.6
   containerized installation. Produces an executive readiness report with a
   0–100 score, category breakdown, blocker list, and remediation steps.

2. **Post-Installation Health Check** — inspects a running AAP 2.6 node
   (containers, secrets, APIs, logs, listeners) and reports PASS/WARN/FAIL with
   a summary.

Both modes are read-only: the script never restarts services, edits config, or
writes files.

## Requirements

- **bash 4.4+** (RHEL 9/10 ship 5.x).
- **Run as the install user** (or run with `--install-user` to target a specific
  user). Containerized AAP 2.6 runs as rootless Podman under a dedicated user.
- **Pre-install mode**: minimal — works with just `bash`, `awk`, `df`, `grep`.
  Additional tools unlock more checks: `podman`, `curl`, `firewall-cmd`, `fio`,
  `chronyc`, `subscription-manager`, `dnf`, `rpm`, `loginctl`, `ssh`.
- **Post-install mode**: `podman`, `iproute2` (`ss`), `curl`. Optional: `rpm`,
  `ausearch`/`journalctl`, `sestatus`, `python3`.

The script degrades gracefully when an optional tool or permission is missing —
it reports INFO/WARN rather than crashing.

## Installation

```bash
chmod +x aap26-healthcheck.sh
```

## Quick Start

```bash
# Pre-install check (default mode) — single-node / all-in-one
./aap26-healthcheck.sh --nodetype all

# Pre-install check — dedicated controller node, enterprise topology
./aap26-healthcheck.sh --nodetype controller --topology enterprise

# Pre-install check — hub node with collection seeding (needs 32GB RAM)
./aap26-healthcheck.sh --nodetype hub --hub-seed

# Pre-install check — bundled/offline install
./aap26-healthcheck.sh --nodetype all --bundled

# Pre-install check — multi-node cluster, test peer connectivity
./aap26-healthcheck.sh --nodetype controller \
  --cluster-nodes hub01.example.com,eda01.example.com \
  --install-user aap

# Post-install health check
./aap26-healthcheck.sh --mode postinstall --nodetype all --verbose
```

## Usage

```
./aap26-healthcheck.sh --nodetype <type> [options]
./aap26-healthcheck.sh --mode postinstall --nodetype <type> [options]
```

### Common Options

| Option | Description |
|---|---|
| `--mode MODE` | `preinstall` (default) or `postinstall` |
| `--nodetype TYPE` | **Required.** Role of this node (see below). |
| `--verbose`, `-v` | Show extra detail. |
| `--no-color` | Disable colored output (useful for cron/CI logs). |
| `--help`, `-h` | Show usage. |

### Pre-Install Options

| Option | Description |
|---|---|
| `--topology TYPE` | `growth` (default) or `enterprise`. |
| `--hub-seed` | Indicates `hub_seed_collections=true` (raises RAM minimum to 32 GB). |
| `--bundled` | Offline/bundled install (raises `/var/tmp` minimum to 3 GB, requires 10 GB in `/tmp`). |
| `--cluster-nodes HOSTS` | Comma-separated peer hostnames to test DNS resolution, SSH, and port connectivity. |
| `--install-dir PATH` | Installation directory to check (default: `$HOME`). |
| `--install-user USER` | Dedicated non-root install user (default: current user). |

### Post-Install Options

| Option | Description |
|---|---|
| `--api-host HOST` | Base host for API probes. Default `https://localhost`. |
| `--token TOKEN` | Bearer token for authenticated API calls. Visible in `ps`/history — prefer the options below. |
| `--token-file FILE` | Read the bearer token from the first line of `FILE`. |
| `--log-lines N` | Lines of container log to scan for errors. Default `200`. |

A token may also be supplied via the `AAP_TOKEN` environment variable.

### Node Types

| Value | Node |
|---|---|
| `controller` | Automation Controller |
| `gateway` | Platform Gateway (+ Envoy proxy) |
| `hub` | Automation Hub (Pulp) |
| `eda` | Event-Driven Ansible |
| `execution` | Execution node (Receptor) |
| `all` | All-in-one / single-node deployment (runs every role check) |

## Pre-Installation Validation

The pre-install mode validates the following categories against documented AAP 2.6
containerized prerequisites. Each check produces PASS, WARN, or FAIL.

### Categories and Checks

#### Operating System
- RHEL distribution (9.4+ or 10.x required; CentOS/Fedora/other = FAIL)
- CPU architecture (x86_64, aarch64, s390x, ppc64le)
- Kernel version (informational)

#### Hardware Resources
- Total RAM >= 16 GB (or 32 GB when `--hub-seed` + `--bundled` with growth topology)
- CPU cores >= 4
- Total disk >= 60 GB on the install directory
- Disk IOPS >= 3000 (requires `fio`; WARN if not installed)

#### Network & Connectivity
- FQDN hostname (not short name, not IP, no underscore, not localhost)
- Hostname DNS resolution
- NTP synchronization (chrony or timedatectl)
- Firewall ports open for the node type (via `firewall-cmd`)
- Container registry reachability (online install only): `registry.redhat.io`,
  `sso.redhat.com`, `catalog.redhat.com`
- Internet access to `access.redhat.com` (online install only)

#### Security (SELinux)
- SELinux runtime mode (Enforcing required, Permissive warned, Disabled = FAIL)
- Persistent `/etc/selinux/config` matches runtime
- SELinux policy is `targeted`
- `container-selinux` RPM installed
- FIPS mode (informational)

#### Users & Permissions
- Install user exists and is non-root
- Home directory present
- Sudo access (passwordless preferred)
- Systemd lingering enabled (`loginctl enable-linger`)
- Subordinate UID/GID ranges (`/etc/subuid`, `/etc/subgid`)
- SSH key present (when `--cluster-nodes` is used)

#### Packages & Repositories
- System registered with Red Hat Subscription Management
- RHEL BaseOS and AppStream repositories enabled
- Podman installed (version 4.0+)
- `ansible-core` available
- Container registry login configured (online install)
- Core utilities (`ss`, `curl`)

#### Storage
- Available disk space on install directory >= 15 GB
- `/var/tmp` space >= 1 GB (3 GB for bundled)
- `/tmp` space >= 10 GB (bundled only)
- Filesystem type (NFS detected = WARN, xfs/ext4 preferred)
- Disk utilization on key mount points

#### Cluster Readiness (optional, with `--cluster-nodes`)
- Peer hostname DNS resolution
- SSH connectivity as the install user
- Port connectivity for node-type-specific ports

### Firewall Ports by Node Type

| Node Type | Required Ports |
|---|---|
| `gateway` | 22, 80, 443, 8443 |
| `controller` | 22, 80, 443, 8443, 27199 |
| `hub` | 22, 80, 443, 8444 |
| `eda` | 22, 80, 443, 8445 |
| `execution` | 22, 443, 27199 |
| `all` | 22, 80, 443, 5432, 6379, 8443, 8444, 8445, 27199 |

### Executive Summary

Every pre-install run ends with an executive summary:

```
================================================================================
  EXECUTIVE SUMMARY
================================================================================

  Readiness Score: 87/100

  Category Breakdown:
    Operating System               PASS  (3/3 passed)
    Hardware Resources             PASS  (4/5 passed, 1 WARN)
    Network & Connectivity         FAIL  (6/8 passed, 1 FAIL, 1 WARN)
    Security (SELinux)             PASS  (4/4 passed)
    Users & Permissions            PASS  (5/5 passed)
    Packages & Repositories        PASS  (4/4 passed)
    Storage                        WARN  (3/4 passed, 1 WARN)

  BLOCKERS (must fix before installation):
    1. [Network & Connectivity] sudo firewall-cmd --permanent --add-port=27199/tcp ...

  WARNINGS (recommended to address):
    1. [Hardware Resources] Install fio to verify >= 3000 IOPS: sudo dnf install -y fio

  PASS: 29   WARN: 2   FAIL: 1   Total checks: 32

  VERDICT: NOT READY — 1 blocker(s) must be resolved before installation
================================================================================
```

The readiness score is computed as: `100 - (FAIL_COUNT × 10) - (WARN_COUNT × 2)`,
clamped to 0–100. FAIL checks are blockers; WARN checks are recommendations.

## Post-Installation Health Check

The post-install mode (`--mode postinstall`) runs the original health check suite
against a running AAP 2.6 node.

### Common Checks (every node type)

- **Preflight** — Podman present and reachable, rootless flag, running user,
  `XDG_RUNTIME_DIR`, and the API auth mode.
- **System resources** — available memory, load average, and disk usage on `/`,
  `/var`, `$HOME`, and the Podman graphroot.
- **SELinux** — runtime mode, persistent config, loaded policy, `container-selinux`,
  container confinement labels, and a best-effort scan of today's AVC denials.
- **Systemd user units** — flags failed `systemctl --user` units.
- **Containers** — running/total counts, stopped containers, unhealthy containers,
  and restart-loop detection.
- **Podman secrets** — node-aware required-secret validation.
- **Log error scan** — scans the last `--log-lines` of each AAP container for
  error signatures.
- **Network listeners** — validates the ports this node should be listening on.

### Role-Specific Checks

- **gateway** — gateway and Envoy/proxy containers; gateway API and login page
  reachability; Fernet `InvalidToken` scan; Redis; PostgreSQL.
- **controller** — web/task containers; `/api/controller/v2/ping/`; dispatcher
  activity; metrics endpoint; Redis; PostgreSQL; Receptor.
- **hub** — Pulp api/content/worker containers; Pulp status endpoint (parsed for
  DB connection and online worker count); Redis; PostgreSQL.
- **eda** — EDA api/worker containers; EDA API; Redis; PostgreSQL.
- **execution** — Receptor container; execution environment images; misplaced
  control-plane container detection.

### Podman Secret Validation

| Group | Secrets |
|---|---|
| database | `postgresql_admin_password` |
| gateway | `gateway_secret_key`, `gateway_db_password`, `gateway_admin_password`, `gateway_redis_url` |
| controller | `controller_channels`, `controller_resource_server`, `controller_postgres`, `controller_secret_key` |
| eda | `eda_resource_server`, `eda_secret_key`, `eda_admin_password`, `eda_db_password` |
| hub | `hub_secret_key`, `hub_collection_signing_passphrase`, `hub_settings`, `hub_database_fields`, `hub_resource_server`, `hub_container_signing_passphrase` |

### Network Listener Validation (Post-Install)

| Node type | Required (FAIL if missing) | Optional (WARN if missing) |
|---|---|---|
| `gateway` | 443, 8446 | — |
| `controller` | 8443 | 8080 |
| `hub` | 8444 | 8081 |
| `eda` | 8445 | 8082 |
| `execution` | — | — |
| `all` | 443, 8443, 8444, 8445, 8446 | 8080, 8081, 8082 |

### Authentication (Post-Install)

Provide a gateway-issued bearer token for authenticated API probes:

1. `--token TOKEN` (visible in process list — use alternatives below)
2. `--token-file FILE`
3. `$AAP_TOKEN` environment variable

## Output and Exit Codes

Every check prints one of:

- `PASS` — meets the requirement
- `WARN` — worth investigating, not a blocker
- `FAIL` — must be resolved (pre-install: blocker; post-install: problem)
- `INFO` — context, or a check that was skipped

| Exit code | Meaning |
|---|---|
| `0` | No FAIL checks (may include warnings). |
| `1` | One or more FAIL checks. |
| `2` | Bad invocation (unknown/missing argument, unreadable token file). |

Safe for cron, systemd timers, or CI:

```bash
./aap26-healthcheck.sh --nodetype all --no-color >> /var/log/aap-readiness.log 2>&1 || \
  echo "AAP readiness check FAILED on $(hostname)" | mail -s "AAP readiness" ops@example.com
```

## Troubleshooting

- **"`systemctl --user` may misbehave"** — you're not in a proper login session.
  Re-enter as the install user with `su - <user>` or `machinectl shell <user>@`.
- **SELinux denial scan skipped** — the install user usually can't read
  `/var/log/audit/audit.log`. Run with audit/`systemd-journal` group access.
- **IOPS not measured** — `fio` is not installed. Install it:
  `sudo dnf install -y fio`
- **"no X container matched"** (post-install) — container naming differs from the
  patterns; adjust the regex in `find_container` / `find_containers`.

## Customizing

The script is plain bash with small, single-purpose functions. Common tweaks:

- **Different firewall ports** → edit the port arrays in `preinstall_network` or
  `check_ports`.
- **External database node** → remove `SECRETS_DATABASE` from that node's branch
  in `validate_secrets`.
- **Adjust RAM/disk thresholds** → modify the constants at the top of
  `preinstall_hardware` / `preinstall_storage`.
- **Add custom checks** → write a function following the `category_start` /
  `pass|warn|fail` / `category_end` pattern.
