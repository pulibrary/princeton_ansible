"""Offline integration checks; never connect to hosts or decrypt secrets.

Syntax/tag checks use a temporary checkout with explicit vault vars_files
omitted. They validate playbook structure, not secret values or live services.
"""
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest

import yaml
from ansible.parsing.dataloader import DataLoader
from ansible.plugins.loader import init_plugin_loader
from ansible.template import Templar, trust_as_template


ROOT = Path(__file__).resolve().parents[2]
PLAYBOOKS = ['proxmox.yml', 'utils/proxmox_updates.yml',
             'utils/proxmox_security_install.yml', 'utils/proxmox_ssh_preflight.yml',
             'utils/proxmox_ha_affinity.yml', 'utils/create_proxmox_vm.yml']


class ProxmoxIntegrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        init_plugin_loader()
        cls.temp = tempfile.TemporaryDirectory(prefix='proxmox-review-')
        cls.addClassCleanup(cls.temp.cleanup)
        cls.checkout = Path(cls.temp.name)
        (cls.checkout / 'ansible.cfg').write_text((ROOT / 'ansible.cfg').read_text())
        (cls.checkout / 'roles').symlink_to(ROOT / 'roles', target_is_directory=True)
        (cls.checkout / 'inventory').mkdir()
        (cls.checkout / 'inventory' / 'hosts.ini').write_text(
            (ROOT / 'inventory/all_projects/proxmox.ini').read_text()
            + '\n[step_ca]\nstep-ca.lib.princeton.edu\n')
        for name in PLAYBOOKS:
            plays = yaml.safe_load((ROOT / 'playbooks' / name).read_text())
            for play in plays:
                if 'vars_files' in play:
                    play['vars_files'] = [p for p in play['vars_files'] if 'vault' not in p]
            dest = cls.checkout / 'playbooks' / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(yaml.safe_dump(plays, sort_keys=False))
        # Preserve both the existing playbooks symlinks and utility paths.
        for name in ('roles', 'group_vars'):
            (cls.checkout / 'playbooks' / name).symlink_to('../' + name, target_is_directory=True)
        for group in ('all', 'proxmox', 'xdr', 'rapid7'):
            dest = cls.checkout / 'group_vars' / group
            dest.mkdir(parents=True, exist_ok=True)
            for path in (ROOT / 'group_vars' / group).glob('*.yml'):
                if 'vault' not in path.name:
                    (dest / path.name).symlink_to(path)

    def run_ansible(self, name, *args):
        env = dict(os.environ, ANSIBLE_CONFIG=str(self.checkout / 'ansible.cfg'),
                   ANSIBLE_LOCAL_TEMP=str(self.checkout / 'tmp'))
        env.pop('ANSIBLE_ROLES_PATH', None)
        result = subprocess.run(
            [str(Path(sys.executable).parent / 'ansible-playbook'),
             'playbooks/' + name, '-e', 'proxmox_user=libdoas', *args],
            cwd=self.checkout, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def test_all_playbooks_parse_in_both_environments(self):
        for name in PLAYBOOKS:
            for environment in ('staging', 'sandbox'):
                with self.subTest(playbook=name, environment=environment):
                    self.run_ansible(name, '--syntax-check', '-e', 'runtime_env=' + environment)

    def test_tagged_ha_run_loads_environment_before_scheduling(self):
        output = self.run_ansible('proxmox.yml', '--list-tasks', '--tags', 'proxmox_ha_affinity')
        self.assertIn('Load environment overrides when present', output)
        self.assertLess(output.index('Load environment overrides when present'),
                        output.index('Schedule HA affinity synchronization'))

    def test_scheduler_selection_and_real_command_arguments(self):
        defaults = yaml.safe_load((ROOT / 'roles/proxmox_ha_affinity/defaults/main.yml').read_text())
        staging = yaml.safe_load((ROOT / 'group_vars/proxmox/staging.yml').read_text())
        tasks = yaml.safe_load((ROOT / 'roles/proxmox_ha_affinity/tasks/main.yml').read_text())
        schedule = next(task for task in tasks if 'ansible.builtin.cron' in task)
        cleanup = next(task for task in tasks if task['name'] == 'Remove HA affinity schedule from inactive nodes')
        cases = [(True, 'lib-pvehpdc-stg03.princeton.edu', True),
                 (True, 'lib-pvehpdc-stg02.princeton.edu', False),
                 (False, 'lib-pvehpdc-stg03.princeton.edu', False)]
        for enabled, host, expected in cases:
            variables = dict(defaults, **staging)
            variables.update(proxmox_ha_affinity_enabled=enabled, inventory_hostname=host)
            templar = Templar(loader=DataLoader(), variables=variables)
            def render(expression):
                return templar.template(trust_as_template(expression))
            with self.subTest(enabled=enabled, host=host):
                selected = all(render('{{ ' + condition + ' }}') for condition in schedule['when'])
                self.assertEqual(selected, expected)
                self.assertEqual(render('{{ ' + cleanup['when'] + ' }}'), not expected)
                command = shlex.split(render(schedule['ansible.builtin.cron']['job']))
                self.assertEqual(command[command.index('--exclude-vmids') + 1:], ['1000'])
                script = '/usr/local/sbin/sync-proxmox-ha-affinity'
                script_args = command[command.index(script) + 1:]
                # Staging is enrollment only: no rule or excluded node.
                self.assertNotIn('--rule', script_args)
                self.assertNotIn('--excluded-node', script_args)
                # Exercise the installed script's argparse without any API calls.
                result = subprocess.run([sys.executable,
                    str(ROOT / 'roles/proxmox_ha_affinity/files/sync-proxmox-ha-affinity.py'),
                    *script_args, '--help'], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
