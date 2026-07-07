#!/usr/bin/env python3
"""
aap26-env-diff.py — Offline comparison of two AAP 2.6 audit results.

Reads two results.json files (produced by aap26-env-audit.yml) and generates
a side-by-side diff report. Does NOT connect to any hosts.

Usage:
    python3 aap26-env-diff.py \
        reports/eng/20250115T103000/results.json \
        reports/dev/20250115T110000/results.json \
        [-o reports/diff-eng-vs-dev.txt]

Exit codes:
    0 — no differences found
    1 — differences found
    2 — usage error
"""

import argparse
import json
import sys
from collections import defaultdict

SEVERITY_ORDER = ['CRITICAL', 'HIGH', 'MEDIUM', 'LOW']

SEVERITY_MAP = {
    'CHK-OS-01': 'HIGH',
    'CHK-OS-03': 'HIGH',
    'CHK-OS-04': 'HIGH',
    'CHK-OS-05': 'HIGH',
    'CHK-OS-08': 'HIGH',
    'CHK-OS-09': 'HIGH',
    'CHK-OS-10': 'HIGH',
    'CHK-OS-13': 'HIGH',
    'CHK-SE-01': 'CRITICAL',
    'CHK-SE-03': 'HIGH',
    'CHK-SE-04': 'HIGH',
    'CHK-SE-05': 'CRITICAL',
    'CHK-DB-01': 'CRITICAL',
    'CHK-DB-02': 'CRITICAL',
    'CHK-DB-03': 'CRITICAL',
    'CHK-DB-08': 'CRITICAL',
    'CHK-DB-26': 'CRITICAL',
    'CHK-DB-29': 'CRITICAL',
    'CHK-DB-30': 'CRITICAL',
    'CHK-HUB-07': 'HIGH',
}


def load_results(path):
    with open(path) as f:
        data = json.load(f)
    checks = {}
    for c in data.get('checks', []):
        checks[c['check_id']] = c
    return data, checks


def representative_value(check_entry):
    """Extract a single representative value from the per-node data."""
    nodes = check_entry.get('nodes', {})
    if not nodes:
        return check_entry.get('status', 'UNKNOWN')
    if '_db' in nodes:
        return str(nodes['_db'].get('value', ''))
    if '_global' in nodes:
        return str(nodes['_global'].get('value', ''))
    values = [str(n.get('value', '')) for n in nodes.values()]
    unique = list(dict.fromkeys(values))
    if len(unique) == 1:
        return unique[0]
    return f"{unique[0]} (+{len(unique)-1} variants)"


def compare(data_a, checks_a, data_b, checks_b):
    env_a = data_a.get('env_name', 'A').upper()
    env_b = data_b.get('env_name', 'B').upper()

    all_ids = sorted(set(list(checks_a.keys()) + list(checks_b.keys())),
                     key=lambda x: (x.split('-')[1], int(x.split('-')[2])))

    diffs = []
    matches = 0
    W, L, C, R = 14, 30, 30, 8

    lines = []
    lines.append('=' * 100)
    lines.append('AAP 2.6 Environment Comparison Report')
    lines.append(f'Environment A: {env_a}  (from: {data_a.get("timestamp", "?")})')
    lines.append(f'Environment B: {env_b}  (from: {data_b.get("timestamp", "?")})')
    lines.append('=' * 100)
    lines.append('')

    current_section = ''
    header = f"{'ID':<{W}}{'Check':<{L}}{env_a:<{C}}{env_b:<{C}}{'RESULT':<{R}}"
    separator = '-' * (W + L + C * 2 + R)

    for chk_id in all_ids:
        section = chk_id.split('-')[1]
        section_names = {
            'OS': 'OS & Infrastructure',
            'SE': 'SELinux',
            'HUB': 'Automation Hub HA',
            'DB': 'External Database',
        }
        if section != current_section:
            current_section = section
            label = section_names.get(section, section)
            lines.append(f'== {label} (CHK-{section}) ==')
            lines.append(header)
            lines.append(separator)

        ca = checks_a.get(chk_id, {})
        cb = checks_b.get(chk_id, {})
        desc = ca.get('description', cb.get('description', ''))[:L - 2]

        val_a = representative_value(ca) if ca else 'N/A'
        val_b = representative_value(cb) if cb else 'N/A'

        status_a = ca.get('status', 'UNKNOWN')
        status_b = cb.get('status', 'UNKNOWN')

        if val_a == val_b and status_a == status_b:
            result = 'MATCH'
            matches += 1
        elif status_a != status_b and 'FAIL' in (status_a, status_b):
            result = 'DIFF !!'
            sev = SEVERITY_MAP.get(chk_id, 'MEDIUM')
            diffs.append({
                'id': chk_id, 'sev': sev,
                'msg': f'{desc}: {env_a}={val_a} ({status_a}), {env_b}={val_b} ({status_b})'
            })
        elif val_a != val_b:
            result = 'DIFF'
            sev = SEVERITY_MAP.get(chk_id, 'LOW')
            diffs.append({
                'id': chk_id, 'sev': sev,
                'msg': f'{desc}: {env_a}={val_a}, {env_b}={val_b}'
            })
        else:
            result = 'MATCH'
            matches += 1

        lines.append(
            f"{chk_id:<{W}}{desc:<{L}}{str(val_a)[:C-2]:<{C}}{str(val_b)[:C-2]:<{C}}{result:<{R}}"
        )

    lines.append('')
    lines.append('=' * 100)
    lines.append('DIFFERENCES REQUIRING ATTENTION (Priority Order)')
    lines.append('=' * 100)

    by_sev = defaultdict(list)
    for d in diffs:
        by_sev[d['sev']].append(d)

    n = 1
    for sev in SEVERITY_ORDER:
        items = by_sev.get(sev, [])
        if items:
            lines.append(f'\n{sev}:')
            for item in items:
                lines.append(f'  {n}. {item["id"]}: {item["msg"]}')
                n += 1

    if not diffs:
        lines.append('  No significant differences detected.')

    lines.append('')
    lines.append('=' * 100)
    lines.append(f'Summary: {matches} matched, {len(diffs)} differences')
    lines.append('=' * 100)

    return '\n'.join(lines), len(diffs)


def main():
    parser = argparse.ArgumentParser(
        description='Compare two AAP 2.6 audit results.json files offline.')
    parser.add_argument('file_a', help='Path to first results.json')
    parser.add_argument('file_b', help='Path to second results.json')
    parser.add_argument('-o', '--output', help='Output file (default: stdout)')
    args = parser.parse_args()

    try:
        data_a, checks_a = load_results(args.file_a)
        data_b, checks_b = load_results(args.file_b)
    except (FileNotFoundError, json.JSONDecodeError) as e:
        print(f'Error: {e}', file=sys.stderr)
        sys.exit(2)

    report, diff_count = compare(data_a, checks_a, data_b, checks_b)

    if args.output:
        with open(args.output, 'w') as f:
            f.write(report + '\n')
        print(f'Diff report written to {args.output}')
        print(f'{diff_count} difference(s) found.')
    else:
        print(report)

    sys.exit(1 if diff_count > 0 else 0)


if __name__ == '__main__':
    main()
