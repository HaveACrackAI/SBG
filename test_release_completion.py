"""Regression: matching main/live cannot hide an omitted accepted branch."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).parent / 'tools'))
from check_release_completion import accepted_inventory, verify_receipt
from build_release import build


class ReleaseInventoryTests(unittest.TestCase):
    def test_published_package_and_installed_files_must_match(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def run(*args):
                return subprocess.check_output(['git', *args], cwd=root, stderr=subprocess.PIPE).decode().strip()
            run('init', '-b', 'main')
            run('config', 'user.name', 'Release test')
            run('config', 'user.email', 'release-test@example.invalid')
            (root / 'solid_building_group_build').mkdir()
            paths = ['solid_building_group_build.rb', 'solid_building_group_build/main.rb', 'solid_building_group_build/release_entry.rb']
            for name in paths:
                (root / name).write_text('# synthetic runtime\n')
            run('add', *paths); run('commit', '-m', 'accepted runtime')
            run('branch', 'accepted-feature')
            package = root / 'release.rbz'
            build(root, package)
            installed = root / 'installed'
            with zipfile.ZipFile(package) as archive:
                archive.extractall(installed)
            self.assertEqual(verify_receipt(root, 'main', ['accepted-feature'], package, installed)['source_package_install'], 'matched')
            (installed / paths[0]).write_text('# stale installed runtime\n')
            with self.assertRaisesRegex(ValueError, 'Installed file'):
                verify_receipt(root, 'main', ['accepted-feature'], package, installed)
            (root / paths[0]).write_text('# later main runtime\n')
            run('add', paths[0]); run('commit', '-m', 'later accepted change')
            with self.assertRaisesRegex(ValueError, 'Package differs'):
                verify_receipt(root, 'main', ['accepted-feature'], package, installed)

    def test_omitted_branch_fails_until_integrated(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def run(*args):
                return subprocess.check_output(['git', *args], cwd=root, stderr=subprocess.PIPE).decode().strip()
            run('init', '-b', 'main')
            run('config', 'user.name', 'Release test')
            run('config', 'user.email', 'release-test@example.invalid')
            (root / 'base').write_text('accepted baseline')
            run('add', 'base'); run('commit', '-m', 'baseline')
            run('checkout', '-b', 'approved-wall-fix')
            (root / 'wall').write_text('approved fix')
            run('add', 'wall'); run('commit', '-m', 'accepted wall fix')
            run('checkout', 'main')
            with self.assertRaisesRegex(ValueError, 'Accepted changes missing'):
                accepted_inventory(root, 'main', ['approved-wall-fix'])
            with self.assertRaisesRegex(ValueError, 'empty inventory'):
                accepted_inventory(root, 'main', [])
            run('merge', '--no-ff', 'approved-wall-fix', '-m', 'release accepted fix')
            self.assertEqual(accepted_inventory(root, 'main', ['approved-wall-fix']), run('rev-parse', 'main'))


if __name__ == '__main__':
    unittest.main()
