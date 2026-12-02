"""Read-only release receipt: accepted work, published source, package and install.

Run after fetching origin. An omitted approved commit is a failure even when
main and the installed payload happen to match. Activation remains a native
entry-point check; this receipt deliberately does not certify it.
"""
import argparse
import hashlib
import io
import json
from pathlib import Path
import subprocess
import tarfile

from build_release import verify_installation, verify_package


def git(root, *args):
    return subprocess.check_output(['git', *args], cwd=root, stderr=subprocess.PIPE)


def accepted_inventory(root, published, accepted):
    if not accepted:
        raise ValueError('List every accepted feature tip; an empty inventory cannot pass')
    missing = []
    for ref in accepted:
        commit = git(root, 'rev-parse', '--verify', ref + '^{commit}').decode().strip()
        result = subprocess.run(['git', 'merge-base', '--is-ancestor', commit, published], cwd=root)
        if result.returncode == 1:
            missing.append(ref)
        elif result.returncode:
            raise ValueError('Unable to verify accepted ancestry')
    if missing:
        raise ValueError('Accepted changes missing from published source: ' + ', '.join(missing))
    return git(root, 'rev-parse', published).decode().strip()


def verify_receipt(root, published, accepted, package, installed):
    source = accepted_inventory(root, published, accepted)
    manifest = verify_package(package)
    # Use the same production exclusions as the existing packager.
    from build_release import PRESERVED, PRIVATE_ASSETS, TEXT_SUFFIXES
    expected = {}
    archive = git(root, 'archive', '--format=tar', source,
                  '--', 'solid_building_group_build.rb', 'solid_building_group_build/')
    with tarfile.open(fileobj=io.BytesIO(archive)) as entries:
        for entry in entries:
            if not entry.isfile():
                continue
            name = entry.name
            path = Path(name)
            if name in PRESERVED or name in PRIVATE_ASSETS or any(p in {'fixtures', '__pycache__'} for p in path.parts) or path.name.startswith('test_') or path.suffix == '.pyc':
                continue
            raw = entries.extractfile(entry).read()
            if path.suffix.lower() in TEXT_SUFFIXES:
                raw = raw.replace(b'\r\n', b'\n')
            expected[name] = hashlib.sha256(raw).hexdigest()
    if manifest['files'] != expected:
        raise ValueError('Package differs from the complete published runtime')
    live = verify_installation(installed)
    if live != manifest:
        raise ValueError('Installed payload differs from the accepted package')
    return {'source': source, 'approved_features': len(accepted),
            'release_id': manifest['release_id'], 'verified_files': len(expected),
            'source_package_install': 'matched', 'native_activation': 'separate check required'}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument('--published-ref', default='origin/main')
    parser.add_argument('--accepted-ref', action='append', required=True)
    parser.add_argument('--package', type=Path, required=True)
    parser.add_argument('--installed-root', type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(verify_receipt(args.root, args.published_ref, args.accepted_ref,
                                    args.package, args.installed_root), indent=2))
