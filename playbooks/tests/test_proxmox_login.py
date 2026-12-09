"""Check account selection in actual playbooks without SSH or vault access.

Run: .venv/bin/python -m unittest discover -s playbooks/tests -v
"""
from pathlib import Path
import unittest
from unittest.mock import patch

from ansible.parsing.dataloader import DataLoader
from ansible.plugins.loader import init_plugin_loader
from ansible.template import Templar, trust_as_template


class ProxmoxLoginTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        init_plugin_loader()

    def test_account_selection_across_proxmox_playbooks(self):
        root = Path(__file__).resolve().parents[1]
        loader = DataLoader()
        expressions = []
        for path in [root / 'proxmox.yml', *sorted((root / 'utils').glob('proxmox_*.yml'))]:
            for play in loader.load_from_file(str(path)):
                for expression in [play.get('remote_user', ''),
                                   play.get('vars', {}).get('proxmox_login_user', '')]:
                    if 'proxmox_ssh_user' in expression:
                        expressions.append((path.name, expression))
        self.assertEqual(len(expressions), 5)
        for filename, expression in expressions:
            fallback = 'bootstrap' if filename in ('proxmox.yml', 'proxmox_ha_affinity.yml') else 'local-test-user'
            cases = [({'proxmox_user': 'libdoas'}, 'libdoas'),
                     ({'proxmox_ssh_user': 'root'}, 'root'),
                     ({'proxmox_user': 'libdoas', 'proxmox_ssh_user': 'explicit-user'}, 'explicit-user'),
                     ({}, fallback)]
            for variables, expected in cases:
                with self.subTest(playbook=filename, variables=variables):
                    with patch.dict('os.environ', {'USER': 'local-test-user'}):
                        actual = Templar(loader=loader, variables=variables).template(
                            trust_as_template(str(expression)))
                    self.assertEqual(actual, expected)


if __name__ == '__main__':
    unittest.main()
