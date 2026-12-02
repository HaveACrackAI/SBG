import tempfile
import unittest
import json
from pathlib import Path
from tools.build_release import build, verify_installation, release_id
from tools.install_release import install, inventory


class ReleaseInstallTest(unittest.TestCase):
    def setUp(self):
        scratch = Path(__file__).parent / 'tmp'
        scratch.mkdir(exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(dir=scratch, prefix='install-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.counter = 0

    def package(self, value, obsolete=False):
        self.counter += 1
        source = self.root / f'source{self.counter}'
        files = {'solid_building_group_build.rb':'loader'+value,
                 'solid_building_group_build/main.rb':'main'+value,
                 'solid_building_group_build/release_entry.rb':'entry'+value}
        if obsolete:
            files['solid_building_group_build/old.rb'] = 'old'
        for name, raw in files.items():
            path = source / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(raw)
        package = self.root / f'release{self.counter}.rbz'
        build(source, package, paths=list(files))
        return package

    def apply(self, package, target, **options):
        return install(package, target, self.root/'recovery', **options)

    def test_clean_and_updated_payloads_identical(self):
        old, new = self.package('1',True), self.package('2')
        clean, updated = self.root/'clean', self.root/'updated'
        self.apply(old, updated)
        self.apply(new, updated)
        self.apply(new, clean)
        self.assertEqual(inventory(clean), inventory(updated))
        self.assertEqual(verify_installation(clean), verify_installation(updated))

    def test_private_and_unknown_files_retained(self):
        target = self.root/'target'
        self.apply(self.package('1'),target)
        private = target/'solid_building_group_build/company_defaults.json'
        private.write_bytes(b'private settings')
        (target/'solid_building_group_build/owner.png').write_bytes(b'private image')
        (target/'another_extension.rb').write_bytes(b'other extension')
        self.apply(self.package('2'),target)
        self.assertEqual(private.read_bytes(), b'private settings')
        self.assertEqual((target/'solid_building_group_build/owner.png').read_bytes(),b'private image')
        self.assertEqual((target/'another_extension.rb').read_bytes(),b'other extension')

    def test_legacy_release_without_recovery_entry_can_update(self):
        target=self.root/'legacy'
        self.apply(self.package('1'),target)
        manifest_path=target/'sbg-release.json'
        manifest=json.loads(manifest_path.read_bytes())
        del manifest['files']['solid_building_group_build/release_entry.rb']
        manifest['release_id']=release_id(manifest['files'])
        (target/'solid_building_group_build/release_entry.rb').unlink()
        manifest_path.write_text(json.dumps(manifest))
        self.apply(self.package('2'),target)
        self.assertTrue((target/'solid_building_group_build/release_entry.rb').exists())

    def test_each_midway_failure_restores_previous_inventory(self):
        old, new = self.package('1',True), self.package('2')
        for step in range(1,5):
            target = self.root/f'target{step}'
            self.apply(old,target)
            before = inventory(target)
            with self.assertRaisesRegex(RuntimeError,'Injected'):
                self.apply(new,target,fail_after=step)
            self.assertEqual(before,inventory(target))

    def test_failed_first_install_removes_only_introduced_entries(self):
        package=self.package('1')
        for existed in [True,False]:
            target=self.root/str(existed)
            if existed:
                target.mkdir()
                (target/'owner.txt').write_bytes(b'keep')
            before=inventory(target)
            with self.assertRaises(RuntimeError):
                self.apply(package,target,fail_after=2)
            self.assertEqual(before,inventory(target))
            self.assertEqual(target.exists(),existed)

    def test_stale_and_collision_refuse_before_changes(self):
        target=self.root/'target'
        self.apply(self.package('1'),target)
        (target/'solid_building_group_build/main.rb').write_bytes(b'owner edit')
        before=inventory(target)
        with self.assertRaises(ValueError):
            self.apply(self.package('2'),target)
        self.assertEqual(before,inventory(target))
        unowned=self.root/'unowned'
        unowned.mkdir()
        (unowned/'solid_building_group_build.rb').write_bytes(b'unowned')
        before=inventory(unowned)
        with self.assertRaises(ValueError):
            self.apply(self.package('3'),unowned)
        self.assertEqual(before,inventory(unowned))

    def test_invalid_package_and_overlapping_recovery_no_changes(self):
        target=self.root/'target'
        target.mkdir()
        (target/'owner.txt').write_bytes(b'keep')
        before=inventory(target)
        invalid=self.root/'invalid.rbz'
        invalid.write_bytes(b'not a zip')
        with self.assertRaises(Exception):
            self.apply(invalid,target)
        self.assertEqual(before,inventory(target))

    def test_activation_failure_rolls_back_all_payload_changes(self):
        old,new=self.package('1',True),self.package('2')
        target=self.root/'activation'
        self.apply(old,target)
        before=inventory(target)
        for failure in [lambda *_:False, lambda *_:(_ for _ in ()).throw(RuntimeError('startup failed'))]:
            with self.assertRaises(RuntimeError):
                self.apply(new,target,verify_activation=failure)
            self.assertEqual(before,inventory(target))
        result=self.apply(new,target,verify_activation=lambda root,manifest:verify_installation(root)==manifest)
        self.assertTrue(result['activation_verified'])
        current=inventory(target)
        with self.assertRaises(ValueError):
            install(self.package('1'),target,target/'recovery')
        self.assertEqual(current,inventory(target))


if __name__=='__main__':
    unittest.main()
