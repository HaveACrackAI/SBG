import hashlib
from contextlib import closing
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest import mock

from setup_library import install, configure_user


class StarterInstallChecks(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source = self.root / 'starter'
        (self.source / 'assets' / 'images').mkdir(parents=True)
        self.asset = self.source / 'assets' / 'images' / 'sample.png'
        self.asset.write_bytes(b'synthetic asset')
        self.manifest = {'files': [{'path': 'images/sample.png', 'sha256': hashlib.sha256(self.asset.read_bytes()).hexdigest()}]}
        self.write_manifest()
        (self.source / 'materials.json').write_text(json.dumps({'materials': [{'id': 'test.base', 'name': 'Synthetic starter',
            'category': 'Test', 'image_path': 'images/sample.png', 'cost': None}]}))
        self.destination = self.root / 'installed'

    def write_manifest(self):
        (self.source / 'asset-manifest.json').write_text(json.dumps(self.manifest))

    def test_fresh_install_and_persistence(self):
        result = install(self.source, self.destination)
        self.assertEqual(result['materials'], 1)
        self.assertEqual((self.destination / 'images/sample.png').read_bytes(), self.asset.read_bytes())
        with closing(sqlite3.connect(self.destination / 'library.sqlite3')) as database:
            row = database.execute('SELECT id,origin,data FROM materials').fetchone()
            self.assertEqual(row[:2], ('test.base', 'personal'))
            self.assertIsNone(json.loads(row[2])['cost'])
            self.assertEqual(database.execute('SELECT count(*) FROM presets').fetchone()[0], 0)

    def test_existing_personal_library_is_untouched(self):
        self.destination.mkdir()
        sentinel = self.destination / 'personal.txt'
        sentinel.write_text('preserve')
        with self.assertRaisesRegex(ValueError, 'never overwritten'):
            install(self.source, self.destination)
        self.assertEqual(sentinel.read_text(), 'preserve')

    def test_corrupt_asset_stops_before_destination(self):
        self.asset.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'checksum'):
            install(self.source, self.destination)
        self.assertFalse(self.destination.exists())

    def test_traversal_stops_before_destination(self):
        self.manifest['files'][0]['path'] = '../outside.png'
        self.write_manifest()
        with self.assertRaisesRegex(ValueError, 'Unsafe'):
            install(self.source, self.destination)
        self.assertFalse(self.destination.exists())

    def test_user_configuration_uses_only_the_selected_new_library(self):
        registry = mock.MagicMock()
        registry.CreateKey.return_value.__enter__.return_value = 'environment'
        with mock.patch('setup_library.sys.platform', 'win32'), mock.patch.dict('sys.modules', {'winreg': registry}):
            configure_user(self.destination)
        calls = registry.SetValueEx.call_args_list
        self.assertEqual({call.args[1] for call in calls}, {'SBG_LIBRARY_STORE_ROOT', 'SBG_LIBRARY_PATH', 'SBG_PYTHON_EXE'})
        for call in calls:
            if call.args[1].startswith('SBG_LIBRARY'):
                self.assertEqual(call.args[-1], str(self.destination.resolve()))

    def test_windows_relative_material_path_is_preserved(self):
        records = {'materials': [{'id': 'test.windows', 'name': 'Windows path', 'image_path': 'images\\sample.png'}]}
        (self.source / 'materials.json').write_text(json.dumps(records))
        install(self.source, self.destination)
        with closing(sqlite3.connect(self.destination / 'library.sqlite3')) as database:
            row = json.loads(database.execute('SELECT data FROM materials').fetchone()[0])
        self.assertEqual(row['image_path'], 'images\\sample.png')

    def test_windows_parent_escape_is_rejected(self):
        (self.source / 'materials.json').write_text(json.dumps({'materials': [{'id': 'test.bad', 'image_path': '..\\outside.png'}]}))
        with self.assertRaisesRegex(ValueError, 'outside its library'):
            install(self.source, self.destination)
        self.assertFalse(self.destination.exists())


if __name__ == '__main__':
    unittest.main()
