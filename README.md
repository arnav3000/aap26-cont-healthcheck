# AAP 2.6 Containerized Health Check

`aap26-healthcheck.sh` runs a role-aware health check against a single
**containerized Ansible Automation Platform 2.6** node. You tell it what the
node is (`--nodetype`), and it runs a common set of system/Podman checks plus
the checks specific to that role, then prints a PASS / WARN / FAIL summary and
exits non-zero if anything failed.

It is read-only: it inspects containers, listeners, secrets, logs, and SELinux
state. It never restarts services, edits config, or writes files.

## Requirements

- **Run as the install user**, not root. Containerized AAP 2.6 runs as rootless
  Podman under a dedicated user with systemd *user* units. Run this in a real
  login session so `XDG_RUNTIME_DIR` is set (e.g. `su - <user>`,
  `machinectl shell`, or an SSH login as that user) — `sudo su` does not set it
  up correctly and `systemctl --user` / rootless Podman will misbehave.
- **bash 4.4+** (RHEL 9/10 ship 5.x).
- **Podman 4.5+** — the secret validation uses `podman secret exists`.
- **iproute2** (`ss`) for the port-listener checks.
- **curl** for the API probes.
- Optional: `rpm` (container-selinux check), `ausearch`/`journalctl` access
  (SELinux denial scan), `sestatus` (policy detail).

The script degrades gracefully when an optional tool or permission is missing —
it reports INFO/WARN rather than crashing.

## Installation

```bash
chmod +x aap26-healthcheck.sh
```

## Usage

```
./aap26-healthcheck.sh --nodetype <controller|gateway|hub|eda|execution|all> --api-host https://your-cluster.example.com --token-file ./mytoken
```

### Options

| Option | Description |
|---|---|
| `--nodetype TYPE` | **Required.** Role of this node (see below). |
| `--api-host HOST` | Base host for API probes. Default `https://localhost`. |
| `--token TOKEN` | Bearer token for authenticated API calls. Visible in `ps`/history — prefer the options below. |
| `--token-file FILE` | Read the bearer token from the first line of `FILE`. |
| `--log-lines N` | Lines of container log to scan for errors. Default `200`. |
| `--verbose`, `-v` | Show extra detail (full container list, log excerpts, denial samples). |
| `--no-color` | Disable colored output (useful for cron/CI logs). |
| `--help`, `-h` | Show usage. |

### Node types

| Value | Node |
|---|---|
| `controller` | Automation Controller |
| `gateway` | Platform Gateway (+ Envoy proxy) |
| `hub` | Automation Hub (Pulp) |
| `eda` | Event-Driven Ansible |
| `execution` | Execution node (Receptor) |
| `all` | All-in-one / single-node deployment (runs every role check) |

### Examples

```bash
# Single-node / all-in-one box
./aap26-healthcheck.sh --nodetype all --verbose

# A dedicated gateway node
./aap26-healthcheck.sh --nodetype gateway

# Controller node, authenticated probes via a token file
./aap26-healthcheck.sh --nodetype controller --token-file ~/.aap/token

# Token via environment variable, custom API host
AAP_TOKEN="$(cat ~/.aap/token)" \
  ./aap26-healthcheck.sh --nodetype controller --api-host https://aap26m.sudo.net
```

## Authentication

Several API endpoints (e.g. the controller metrics endpoint) only return real
data when authenticated. Provide a gateway-issued bearer token in one of three
ways, in precedence order:

1. `--token TOKEN`
2. `--token-file FILE`
3. `$AAP_TOKEN` environment variable

The token is never printed; preflight only reports its source. Passing it on the
command line triggers a warning because it is visible in the process list and
shell history — prefer `--token-file` or `$AAP_TOKEN`.

**How results are interpreted:** any HTTP response (including `401`/`403`) proves
a service is listening, so a reachable-but-unauthenticated endpoint is a PASS
when no token is supplied. When a token *is* supplied, a `401`/`403` becomes a
WARN, since a rejected token points at an invalid, expired, or under-scoped
credential rather than a dead service. Only a refused/timed-out connection is a
FAIL.

## What it checks

### Common checks (every node type)

- **Preflight** — Podman present and reachable, rootless flag, running user,
  `XDG_RUNTIME_DIR`, and the API auth mode.
- **System resources** — available memory, load average, and disk usage on `/`,
  `/var`, `$HOME`, and the Podman graphroot.
- **SELinux** — runtime mode (Enforcing = PASS, Permissive = WARN,
  Disabled = FAIL); persistent `/etc/selinux/config` vs runtime (reboot safety);
  loaded policy is `targeted`; `container-selinux` installed; a running
  container is actually confined as `container_t`; and a best-effort scan of
  today's AVC denials.
- **Systemd user units** — flags failed `systemctl --user` units.
- **Containers** — running/total counts, stopped containers, unhealthy
  containers, and restart-loop detection.
- **Podman secrets** — node-aware required-secret validation (see below).
- **Log error scan** — scans the last `--log-lines` of each AAP container for
  error signatures (`error`, `critical`, `traceback`, `InvalidToken`, etc.).
- **Network listeners** — validates the ports this node should be listening on
  (see below).

### Role-specific checks

- **gateway** — gateway and Envoy/proxy containers; gateway API and login page
  reachability; an explicit scan for Fernet `InvalidToken` (the secret-key
  mismatch failure mode); Redis; PostgreSQL.
- **controller** — web/task containers; `/api/controller/v2/ping/`; dispatcher
  activity; the metrics endpoint; Redis; PostgreSQL; Receptor container.
- **hub** — Pulp api/content/worker containers; the unauthenticated Pulp status
  endpoint (parsed for DB-connected + online worker count); Redis; PostgreSQL.
- **eda** — EDA api/worker containers; the EDA API; Redis; PostgreSQL.
- **execution** — Receptor container; execution environment images present; and
  a warning if control-plane containers are running where they shouldn't be.

Container discovery is pattern-based off `podman ps`, so it adapts to naming
differences. If a component's container name doesn't match, you'll see a
"no X container matched" warning rather than a silent miss.

## Podman secret validation

Each expected secret is checked with `podman secret exists NAME`; only exit code
0 counts as present, anything else is a FAIL. Secrets are grouped by component
and validated according to node type.

| Group | Secrets |
|---|---|
| database | `postgresql_admin_password` |
| gateway | `gateway_secret_key`, `gateway_db_password`, `gateway_admin_password`, `gateway_redis_url` |
| controller | `controller_channels`, `controller_resource_server`, `controller_postgres`, `controller_secret_key` |
| eda | `eda_resource_server`, `eda_secret_key`, `eda_admin_password`, `eda_db_password` |
| hub | `hub_secret_key`, `hub_collection_signing_passphrase`, `hub_settings`, `hub_database_fields`, `hub_resource_server`, `hub_container_signing_passphrase` |

| Node type | Validated groups |
|---|---|
| gateway | database + gateway |
| controller | database + controller |
| hub | database + hub |
| eda | database + eda |
| execution | none (Receptor uses TLS certs, not these secrets) |
| all | every group |

**Topology note:** the `database` group lives on the node hosting the managed
PostgreSQL. On a node that points at an external/remote database it will be
absent and reported as FAIL — move `SECRETS_DATABASE` out of that node's branch
in `validate_secrets` for that topology.

## Network listener validation

Derived from the AAP 2.6 "Network ports and protocols" table. Only the
**destination** side (a local listener) is verifiable from the node itself;
outbound/source flows (e.g. node → external DB) need a reachability test with a
target host. Listeners are checked with `ss`.

| Node type | Required (FAIL if missing) | Optional (WARN if missing) |
|---|---|---|
| gateway | 443, 8446 | — |
| controller | 8443 | 8080 |
| hub | 8444 | 8081 |
| eda | 8445 | 8082 |
| execution | — | — |
| all | 443, 8443, 8444, 8445, 8446 | 8080, 8081, 8082 |

The component ports are the configurable `*_nginx_http_port` /
`*_nginx_https_port` inventory values; adjust the numbers in `check_ports` if
you've overridden them. HTTPS ports are treated as required; the paired HTTP
ports are optional (they are typically redirects and may be disabled).

Shared infrastructure ports are checked only when the relevant container is
local, so split / external-DB topologies don't produce false failures:

- **PostgreSQL 5432** — controller, gateway, hub, eda, all
- **Redis 6379** — gateway, eda, all
- **Redis cluster bus 16379** — informational; only present on a clustered
  (multi-node HA) Redis

## Output and exit codes

Every check prints one of:

- `PASS` — healthy
- `WARN` — worth investigating, not necessarily broken
- `FAIL` — a real problem
- `INFO` — context, or a check that was skipped (e.g. no permission)

The run ends with a summary line counting each, plus an overall verdict.

| Exit code | Meaning |
|---|---|
| `0` | No FAIL checks (may include warnings). |
| `1` | One or more FAIL checks. |
| `2` | Bad invocation (unknown/missing argument, unreadable token file). |

This makes it safe to drop into cron, a systemd timer, or a monitoring wrapper:

```bash
./aap26-healthcheck.sh --nodetype all --no-color >> /var/log/aap-health.log 2>&1 || \
  echo "AAP health check FAILED on $(hostname)" | mail -s "AAP health" ops@example.com
```

## Troubleshooting the checks themselves

- **"`systemctl --user` may misbehave" / no failed-unit data** — you're not in a
  proper login session. Re-enter as the install user with `su - <user>` or
  `machinectl shell <user>@`.
- **SELinux denial scan skipped** — the rootless install user usually can't read
  `/var/log/audit/audit.log`. Run that node's check under an account with audit
  or `systemd-journal` group access if you want the scan to run.
- **Infra port shows WARN despite a healthy DB/Redis** — the container may bind
  pod-internally rather than publishing to the host. The dedicated PostgreSQL
  (`pg_isready`) and Redis presence checks are the authoritative health signals.
- **"no X container matched"** — container naming differs from the patterns;
  tighten the regex in `find_container` / `find_containers`.

## Single-Environment Prerequisite Audit (Phase 1)

An Ansible-based audit playbook that validates one environment at a time against
Red Hat AAP 2.6 containerized prerequisites. Each run produces a per-check
PASS/WARN/FAIL/UNKNOWN report. This does **not** modify the existing bash
script — it is a separate workflow.

### Phase 1 Scope — 73 Checks

| Category | CHK IDs | Count |
|---|---|---|
| OS & Infrastructure | CHK-OS-01 .. CHK-OS-13 | 13 |
| SELinux | CHK-SE-01 .. CHK-SE-10 | 10 |
| Automation Hub HA | CHK-HUB-01 .. CHK-HUB-19 | 19 |
| External Database | CHK-DB-01 .. CHK-DB-31 | 31 |

All checks are read-only except CHK-HUB-07 (NFS write test: creates and
removes one test file on shared storage).

### Requirements

- Ansible 2.14+ with access to the target environment
- `ansible-vault` for DB credentials
- `psql` client on the Ansible control node (for external DB checks)
- `fio` on target nodes (optional, for IOPS measurement)
- Python 3.6+ (for the optional offline diff script)

### Setup

1. **Inventory** — copy and customize the example for your environment:

   ```bash
   cp inventory/eng.ini.example inventory/eng.ini
   # Edit: set hostnames for your environment
   ```

   Each environment gets its own inventory file with standard AAP groups:
   `automationgateway`, `automationcontroller`, `automationhub`,
   `automationeda`, `execution_nodes`, `redis`, `database`.

2. **Vault credentials** — DB access uses ansible-vault:

   ```bash
   cp group_vars/all/vault_credentials.yml.example group_vars/all/vault_credentials.yml
   vi group_vars/all/vault_credentials.yml
   ansible-vault encrypt group_vars/all/vault_credentials.yml
   ```

   The vault file is in `.gitignore` — never commit unencrypted credentials.

3. **Run the audit** against each environment:

   ```bash
   ansible-playbook -i inventory/eng.ini aap26-env-audit.yml \
     -e "env_name=eng" --ask-vault-pass

   ansible-playbook -i inventory/dev.ini aap26-env-audit.yml \
     -e "env_name=dev" --ask-vault-pass
   ```

4. **View reports** — output is written to `reports/<env_name>/<timestamp>/`:

   ```
   reports/eng/20250115T103000/audit-report.txt    # Human-readable
   reports/eng/20250115T103000/results.json         # Machine-readable
   ```

### Check Statuses

| Status | Meaning |
|---|---|
| `PASS` | Meets or exceeds Red Hat prerequisite baseline |
| `WARN` | Marginal or informational concern |
| `FAIL` | Does not meet the requirement — must fix before installation |
| `UNKNOWN` | Check could not run (with reason: missing tool, unreachable host) |

### Extra Variables

| Variable | Default | Description |
|---|---|---|
| `env_name` | (required) | Environment label for report directory and header |
| `check_external_db` | `true` | Run CHK-DB-01..31 |
| `check_hub_ha` | `true` | Run CHK-HUB-01..19 |
| `db_port` | `25011` | PostgreSQL port |

### Optional: Offline Environment Diff

To compare two environments after running audits on each:

```bash
python3 aap26-env-diff.py \
  reports/eng/20250115T103000/results.json \
  reports/dev/20250115T110000/results.json \
  -o reports/diff-eng-vs-dev.txt
```

This script reads two `results.json` files and produces a side-by-side diff
report with prioritized differences (CRITICAL > HIGH > MEDIUM > LOW). It does
**not** connect to any hosts. Exit code 0 = no diffs, 1 = diffs found.

### Customer-Specific Defaults

The role defaults (`roles/env_facts/defaults/main.yml`) are pre-configured for
the customer topology:

- RHEL 9.8 on AAP component nodes, RHEL 8.10 on DB servers
- PostgreSQL 17 (PGDG) on custom port 25011
- Uniform hardware minimums: 4 CPU / 16 GB RAM / 60 GB disk / 3000 IOPS
- 4 gateway nodes (HA+LB), 2 hub nodes (HA, shared storage), 6 Redis nodes
- Hub DB name resolved at runtime from the installer inventory

### File Layout

```
aap26-env-audit.yml                       # Single-env audit playbook
aap26-env-diff.py                         # Optional offline diff (no hosts)
inventory/
  eng.ini.example                         # ENG environment inventory template
  dev.ini.example                         # DEV environment inventory template
group_vars/all/vault_credentials.yml.example  # Vault credential template
roles/env_facts/
  defaults/main.yml                       # Customer-specific defaults & baselines
  tasks/
    main.yml                              # Role entry point
    os_facts.yml                          # CHK-OS-01..13
    selinux_facts.yml                     # CHK-SE-01..10
    hub_ha_facts.yml                      # CHK-HUB-01..19
    ext_db_facts.yml                      # CHK-DB-01..31
templates/
  audit-report.txt.j2                     # Human-readable report template
  results.json.j2                         # Machine-readable JSON template
reports/                                  # Generated reports (gitignored)
```

## Customizing

The script is plain bash with small, single-purpose functions. Common tweaks:

- **Different NGINX ports** → edit the port lists in `check_ports`.
- **External database node** → remove `SECRETS_DATABASE` from that node's branch
  in `validate_secrets`.
- **Different container names** → adjust the `find_container` patterns in the
  relevant role function.
- **EDA colocated on the controller** → add `SECRETS_EDA` to the `controller`
  branch of `validate_secrets`.
