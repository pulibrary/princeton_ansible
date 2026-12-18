import importlib.util
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    'sync', Path(__file__).parents[1] / 'files' / 'sync-proxmox-ha-affinity.py')
sync = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sync)


class SyncTests(unittest.TestCase):
    def setUp(self):
        self.status = [{'type': 'cluster', 'quorate': 1}, {'type': 'node', 'name': 'witness'}]
        self.vms = [{'type': 'qemu', 'vmid': 100, 'status': 'running'},
                    {'type': 'qemu', 'vmid': 200, 'status': 'stopped'},
                    {'type': 'qemu', 'vmid': 300, 'template': 1},
                    {'type': 'lxc', 'vmid': 400}]
        self.managed = []
        self.rules = []
        self.writes = []

    def api(self, method, path, **params):
        if method != 'get':
            self.writes.append((method, path, params))
            return
        return {'/cluster/status': self.status, '/cluster/resources': self.vms,
                '/cluster/ha/resources': self.managed, '/cluster/ha/rules': self.rules}[path]

    def run_sync(self, excluded_vmids=()):
        with patch.object(sync, 'api', side_effect=self.api):
            sync.synchronize('test-rule', 'witness', excluded_vmids)

    def test_excluded_vm_is_not_enrolled_or_added_to_rule(self):
        self.vms.append({'type': 'qemu', 'vmid': 1000, 'status': 'running'})
        self.run_sync([1000])
        enrollments = [params['sid'] for method, path, params in self.writes
                       if path == '/cluster/ha/resources']
        self.assertEqual(enrollments, ['vm:100', 'vm:200'])
        self.assertEqual(self.writes[-1][2]['resources'], 'vm:100,vm:200')

    def test_excluded_vm_is_removed_from_rule_without_unregistering_ha(self):
        self.existing_rule(resources='vm:100,vm:200,vm:1000')
        self.managed.append({'sid': 'vm:1000'})
        self.vms.append({'type': 'qemu', 'vmid': '1000', 'status': 'running'})
        self.run_sync([1000])
        self.assertEqual(len(self.writes), 1)
        self.assertEqual(self.writes[0][:2], ('set', '/cluster/ha/rules/test-rule'))
        self.assertEqual(self.writes[0][2]['resources'], 'vm:100,vm:200')

    def existing_rule(self, **changes):
        rule = dict(rule='test-rule', type='node-affinity', resources='vm:200,vm:100',
                    nodes='witness', affinity='negative', strict=1, digest='abc',
                    disable=1, comment='Keep this')
        rule.update(changes)
        self.rules = [rule]
        self.managed = [{'sid': 'vm:100'}, {'sid': 'vm:200'}]

    def test_enrollment_preserves_state_and_excludes_templates_containers(self):
        self.run_sync()
        self.assertEqual(self.writes, [
            ('create', '/cluster/ha/resources', dict(sid='vm:100', state='started')),
            ('create', '/cluster/ha/resources', dict(sid='vm:200', state='stopped')),
            ('create', '/cluster/ha/rules', dict(rule='test-rule', type='node-affinity',
             resources='vm:100,vm:200', nodes='witness', affinity='negative', strict=1))])

    def test_unchanged_rule_and_existing_ha_states_are_untouched(self):
        self.existing_rule()
        self.run_sync()
        self.assertEqual(self.writes, [])

    def test_updates_membership_with_digest_preserving_other_settings(self):
        self.existing_rule(resources='vm:100,vm:999')
        self.run_sync()
        self.assertEqual(self.writes, [('set', '/cluster/ha/rules/test-rule',
            dict(type='node-affinity', digest='abc', resources='vm:100,vm:200',
                 nodes='witness', affinity='negative', strict=1))])

    def test_update_command_includes_required_api_type(self):
        self.existing_rule(resources='vm:100')
        responses = [self.status, self.vms, self.managed, self.rules, None]
        results = [subprocess.CompletedProcess([], 0, sync.json.dumps(row), '')
                   for row in responses]
        with patch.object(sync.subprocess, 'run', side_effect=results) as run:
            sync.synchronize('test-rule', 'witness')
        command = run.call_args.args[0]
        self.assertEqual(command[:3], ['/usr/bin/pvesh', 'set', '/cluster/ha/rules/test-rule'])
        self.assertIn('--type', command)
        self.assertEqual(command[command.index('--type') + 1], 'node-affinity')

    def test_no_quorum_prevents_all_writes(self):
        self.status[0]['quorate'] = 0
        with self.assertRaisesRegex(RuntimeError, 'not quorate'):
            self.run_sync()
        self.assertEqual(self.writes, [])

    def test_unknown_state_prevents_even_partial_enrollment(self):
        self.vms[1]['status'] = 'unknown'
        with self.assertRaisesRegex(RuntimeError, 'unknown state'):
            self.run_sync()
        self.assertEqual(self.writes, [])

    def test_empty_inventory_retains_rule(self):
        self.vms = []
        self.run_sync()
        self.assertEqual(self.writes, [])

    def test_wrong_rule_type_prevents_enrollment(self):
        self.existing_rule(type='resource-affinity')
        with self.assertRaisesRegex(RuntimeError, 'not a node-affinity'):
            self.run_sync()
        self.assertEqual(self.writes, [])

    def test_without_excluded_node_only_enrolls_and_leaves_rules_alone(self):
        self.status = [{'type': 'cluster', 'quorate': 1}]
        self.existing_rule(resources='vm:100')
        self.managed = []
        with patch.object(sync, 'api', side_effect=self.api) as api:
            sync.synchronize(excluded_vmids=[])
        self.assertEqual(self.writes, [
            ('create', '/cluster/ha/resources', dict(sid='vm:100', state='started')),
            ('create', '/cluster/ha/resources', dict(sid='vm:200', state='stopped'))])
        self.assertNotIn('/cluster/ha/rules', [call.args[1] for call in api.call_args_list])

    def test_excluded_node_needs_a_rule_id(self):
        with patch.object(sync, 'api', side_effect=self.api):
            with self.assertRaisesRegex(ValueError, 'rule id'):
                sync.synchronize(None, 'witness')
        self.assertEqual(self.writes, [])

    def test_api_failure_does_not_write_a_partial_list(self):
        with patch.object(sync, 'api', side_effect=subprocess.CalledProcessError(1, 'pvesh')):
            with self.assertRaises(subprocess.CalledProcessError):
                sync.synchronize('test-rule', 'witness')
        self.assertEqual(self.writes, [])


if __name__ == '__main__':
    unittest.main()
