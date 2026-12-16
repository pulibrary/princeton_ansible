#!/usr/bin/python3
"""Enroll cluster VMs in HA and, optionally, maintain one strict negative
affinity rule that keeps them off a single node."""

import argparse
import json
import subprocess
import sys
import syslog


def api(method, path, **params):
    command = ['/usr/bin/pvesh', method, path, '--output-format', 'json']
    for key, value in params.items():
        command.extend(['--' + key, str(value)])
    result = subprocess.run(command, check=True, capture_output=True, text=True, timeout=60)
    return json.loads(result.stdout) if result.stdout.strip() else None


def synchronize(rule_id=None, excluded_node=None, excluded_vmids=()):
    excluded_vmids = {int(vmid) for vmid in excluded_vmids}
    status = api('get', '/cluster/status')
    if not any(row.get('type') == 'cluster' and row.get('quorate') == 1 for row in status):
        raise RuntimeError('Cluster is not quorate; leaving HA configuration unchanged')
    manage_rule = bool(excluded_node)
    if manage_rule and not rule_id:
        raise ValueError('An excluded node needs a rule id')
    if manage_rule and not any(row.get('type') == 'node' and row.get('name') == excluded_node
                               for row in status):
        raise RuntimeError('Excluded node is not in this cluster')

    vms = [row for row in api('get', '/cluster/resources', type='vm')
           if row['type'] == 'qemu' and not row.get('template')
           and int(row['vmid']) not in excluded_vmids]
    if not vms:
        # An empty resources list is invalid; retain the existing rule.
        syslog.syslog(syslog.LOG_WARNING, 'No VMs found; retaining existing HA rule')
        return
    managed = {row['sid'] for row in api('get', '/cluster/ha/resources')}
    current = None
    if manage_rule:
        rules = api('get', '/cluster/ha/rules')
        current = next((row for row in rules if row['rule'] == rule_id), None)
        if current and current['type'] != 'node-affinity':
            raise RuntimeError('Target rule is not a node-affinity rule')
    # Validate every new VM before enrolling any; unknown/offline status must
    # never be interpreted as a request to stop a guest.
    for vm in vms:
        if f"vm:{vm['vmid']}" not in managed and vm.get('status') not in ('running', 'stopped'):
            raise RuntimeError(f"VM {vm['vmid']} has unknown state; retry on the next run")
    for vm in sorted(vms, key=lambda row: int(row['vmid'])):
        sid = f"vm:{vm['vmid']}"
        if sid not in managed:
            api('create', '/cluster/ha/resources', sid=sid,
                state='started' if vm['status'] == 'running' else 'stopped')
            syslog.syslog(syslog.LOG_INFO, f'Enrolled {sid} in HA')

    if not manage_rule:
        # Enrollment only; existing HA rules are left as they are.
        return

    resources = ','.join(f"vm:{vmid}" for vmid in sorted({int(vm['vmid']) for vm in vms}))
    desired = dict(resources=resources, nodes=excluded_node, affinity='negative', strict=1)
    if current:
        # Preserve administrative disable/comment settings and all other rules.
        unchanged = (set(current.get('resources', '').split(',')) == set(resources.split(','))
                     and current.get('nodes') == excluded_node
                     and current.get('affinity') == 'negative'
                     and str(current.get('strict')) == '1')
        if unchanged:
            return
        api('set', f'/cluster/ha/rules/{rule_id}', type='node-affinity',
            digest=current['digest'], **desired)
    else:
        api('create', '/cluster/ha/rules', rule=rule_id, type='node-affinity', **desired)
    syslog.syslog(syslog.LOG_INFO, f'Synchronized {rule_id} with {len(vms)} VMs')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rule', help='node-affinity rule id; needed with --excluded-node')
    parser.add_argument('--excluded-node',
                        help='keep VMs off this node; omit to only enroll VMs in HA')
    parser.add_argument('--exclude-vmids', nargs='*', type=int, default=[])
    args = parser.parse_args()
    if args.excluded_node and not args.rule:
        parser.error('--excluded-node requires --rule')
    syslog.openlog('proxmox-ha-affinity')
    try:
        synchronize(args.rule, args.excluded_node, args.exclude_vmids)
    except (RuntimeError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        detail = error.stderr if isinstance(error, subprocess.CalledProcessError) else str(error)
        syslog.syslog(syslog.LOG_ERR, f'HA affinity synchronization failed: {detail}')
        print(f'HA affinity synchronization failed: {detail}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
