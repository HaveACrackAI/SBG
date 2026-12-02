"""Workspace-only package fixtures; never touches a real SketchUp installation."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
import zipfile

from tools.build_release import MANIFEST, PRESERVED, build, read_manifest, release_id, verify_installation, verify_package


class ReleasePackageTests(unittest.TestCase):
    def setUp(self):
        fixture_root = Path(__file__).resolve().parent / "tmp"
        fixture_root.mkdir(exist_ok=True)
        self.tmp = tempfile.TemporaryDirectory(prefix="release-test-", dir=fixture_root)
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.assertTrue(self.root.resolve().is_relative_to(fixture_root.resolve()))
        self.source = self.root / "source"
        (self.source / "solid_building_group_build").mkdir(parents=True)
        self.files = ["solid_building_group_build.rb", "solid_building_group_build/main.rb", "solid_building_group_build/icon.png"]
        (self.source / self.files[0]).write_bytes(b"# loader\r\n")
        (self.source / self.files[1]).write_bytes(b"# complete current toolset\r\n")
        (self.source / self.files[2]).write_bytes(b"\x89PNG\r\n\x1a\n")
        self.files.append('solid_building_group_build/release_entry.rb')
        (self.source / self.files[-1]).write_bytes(b'# recovery entry\n')

    def package(self, name="release.rbz"):
        output = self.root / name
        build(self.source, output, self.files)
        return output

    def test_reproducible_complete_package_and_binary_preservation(self):
        first, second = self.package(), self.package("same-release.rbz")
        self.assertEqual(first.read_bytes(), second.read_bytes())
        with zipfile.ZipFile(first) as archive:
            self.assertEqual(archive.read(self.files[0]), b"# loader\n")
            self.assertEqual(archive.read(self.files[2]), b"\x89PNG\r\n\x1a\n")
        with self.assertRaises(ValueError):
            build(self.source, first, self.files)

    def test_clean_and_overlay_update_have_identical_release_payload(self):
        package = self.package()
        clean, upgraded = self.root / "clean", self.root / "upgraded"
        (upgraded / "solid_building_group_build").mkdir(parents=True)
        (upgraded / self.files[1]).write_text("old tools")
        config = upgraded / PRESERVED[0]
        config.write_text('{"owner":"keep my settings"}')
        # A previously verified archive is unpacked only into temporary fixtures.
        verify_package(package)
        for target in [clean, upgraded]:
            with zipfile.ZipFile(package) as archive:
                archive.extractall(target)
        self.assertEqual(verify_installation(clean), verify_installation(upgraded))
        for relative in self.files + [MANIFEST]:
            self.assertEqual((clean / relative).read_bytes(), (upgraded / relative).read_bytes())
        self.assertEqual(config.read_text(), '{"owner":"keep my settings"}')

    def test_missing_changed_or_extra_archive_file_refused(self):
        package = self.package()
        with zipfile.ZipFile(package) as archive:
            contents = {name: archive.read(name) for name in archive.namelist()}
        for name, mutation in [
            ("missing", lambda rows: rows.pop(self.files[1])),
            ("changed", lambda rows: rows.update({self.files[1]: b"broken"})),
            ("extra", lambda rows: rows.update({"../unsafe.rb": b"bad"})),
        ]:
            rows = contents.copy()
            mutation(rows)
            candidate = self.root / f"{name}.rbz"
            with zipfile.ZipFile(candidate, "w") as archive:
                for path, raw in rows.items():
                    archive.writestr(path, raw)
            with self.assertRaises(ValueError):
                verify_package(candidate)

    def test_installation_verifier_is_read_only_and_refuses_damage(self):
        package = self.package()
        installed = self.root / "installed"
        with zipfile.ZipFile(package) as archive:
            archive.extractall(installed)
        target = installed / self.files[1]
        target.write_bytes(b"changed")
        before = target.read_bytes()
        with self.assertRaises(ValueError):
            verify_installation(installed)
        self.assertEqual(target.read_bytes(), before)
        target.unlink()  # Temporary fixture only.
        with self.assertRaises(ValueError):
            verify_installation(installed)

    def test_obsolete_executable_is_refused_without_deleting_user_files(self):
        package = self.package()
        installed = self.root / "installed"
        with zipfile.ZipFile(package) as archive:
            archive.extractall(installed)
        cache = installed / "solid_building_group_build/__pycache__/main.pyc"
        cache.parent.mkdir()
        cache.write_bytes(b"generated cache")
        verify_installation(installed)
        extra = installed / "solid_building_group_build/obsolete_tool.rb"
        extra.write_text("old tool")
        with self.assertRaisesRegex(ValueError, "Unexpected old or local executable"):
            verify_installation(installed)
        self.assertEqual(extra.read_text(), "old tool")

    def test_unsafe_paths_local_settings_and_identity_refused(self):
        for path in ["../escape.rb", "solid_building_group_build/../escape.rb", "C:/escape.rb", PRESERVED[0], "solid_building_group_build/icons/company-report-logo.png"]:
            with self.assertRaises(ValueError):
                build(self.source, self.root / "unsafe.rbz", self.files + [path])
        manifest = verify_package(self.package())
        manifest["release_id"] = "0" * 64
        with self.assertRaises(ValueError):
            read_manifest(json.dumps(manifest).encode())
        manifest["files"]["SOLID_BUILDING_GROUP_BUILD.rb"] = hashlib.sha256(b"different").hexdigest()
        manifest["release_id"] = release_id(manifest["files"])
        with self.assertRaises(ValueError):
            read_manifest(json.dumps(manifest).encode())


if __name__ == "__main__":
    unittest.main()
