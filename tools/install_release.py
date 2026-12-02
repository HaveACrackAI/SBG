"""Transactional complete-payload installation. Close SketchUp before use.

This handles on-disk payloads, not Extension Manager activation or host startup.
"""
from __future__ import annotations
import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile
import uuid
import zipfile
try:
    from .build_release import MANIFEST, verify_package, verify_installation
except ImportError:
    from build_release import MANIFEST, verify_package, verify_installation


def checked_root(path):
    path = Path(path).absolute()
    for part in [path, *path.parents]:
        if part.is_symlink() or (hasattr(part, 'is_junction') and part.is_junction()):
            raise ValueError(f'Linked installation path: {part}')
    return path.resolve()


def inventory(root):
    if not root.exists():
        return {}
    result = {}
    for path in root.rglob('*'):
        if path.is_symlink() or (hasattr(path, 'is_junction') and path.is_junction()):
            raise ValueError(f'Linked installation entry: {path}')
        relative = path.relative_to(root).as_posix()
        result[relative] = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None
    folded = [name.casefold() for name in result]
    if len(set(folded)) != len(folded):
        raise ValueError('Installation entries collide on Windows')
    return result


def atomic_write(path, raw):
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, name = tempfile.mkstemp(prefix='.sbg-install-', dir=path.parent)
    try:
        with os.fdopen(descriptor, 'wb') as stream:
            stream.write(raw)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def install(package, target, rollback_root, *, fail_after=None, verify_activation=None):
    """Install verified bytes; on exceptions restore the exact previous payload.

    fail_after is a test-only injection after N committed payload mutations.
    Unknown files are retained; collisions and changed prior releases refuse.
    """
    package = Path(package)
    manifest = verify_package(package)
    with zipfile.ZipFile(package) as archive:
        payload = {name: archive.read(name) for name in [*manifest['files'], MANIFEST]}
    # Check captured bytes too, so a package replacement during reading cannot install unchecked content.
    for name, digest in manifest['files'].items():
        if hashlib.sha256(payload[name]).hexdigest() != digest:
            raise ValueError('Package changed during preparation')
    from_manifest = json.loads(payload[MANIFEST])
    if from_manifest != manifest:
        raise ValueError('Package manifest changed during preparation')
    target, rollback_root = checked_root(target), checked_root(rollback_root)
    if target == rollback_root or target in rollback_root.parents or rollback_root in target.parents:
        raise ValueError('Rollback storage must be separate from the installation')
    existed = target.exists()
    baseline = inventory(target)
    old = verify_installation(target, require_entry=False) if (target / MANIFEST).exists() else None
    owned = set(old['files']) | {MANIFEST} if old else set()
    folded = {name.casefold(): name for name in baseline}
    for name in payload:
        for part in Path(name).parts:
            stem = part.split('.')[0].upper()
            if (part.endswith((' ', '.')) or any(character in '<>"|?*' or ord(character)<32 for character in part)
                    or stem in {'CON', 'PRN', 'AUX', 'NUL', *[f'COM{i}' for i in range(1,10)], *[f'LPT{i}' for i in range(1,10)]}):
                raise ValueError(f'Unsafe Windows payload entry: {name}')
        collision = folded.get(name.casefold())
        if collision and (collision != name or name not in owned):
            raise ValueError(f'New release would overwrite an unowned entry: {collision}')
        for parent in Path(name).parents:
            key = parent.as_posix()
            if key in payload:
                raise ValueError(f'Payload file is also a directory: {key}')
            if key != '.' and key in baseline and baseline[key] is not None:
                raise ValueError(f'Payload parent is not a directory: {key}')
    changes = sorted(name for name, raw in payload.items()
                     if baseline.get(name) != hashlib.sha256(raw).hexdigest())
    obsolete = sorted(owned - payload.keys())
    touched = changes + obsolete
    backup = rollback_root / ('sbg-' + uuid.uuid4().hex)
    backup.mkdir(parents=True, exist_ok=False)
    originals = {}
    for name in touched:
        path = target / name
        originals[name] = path.read_bytes() if path.is_file() else None
        if originals[name] is not None:
            atomic_write(backup / 'files' / name, originals[name])
    atomic_write(backup / 'transaction.json', json.dumps({'target':str(target), 'previous_release':old and old['release_id'],
                 'release':manifest['release_id'], 'changed':changes, 'obsolete':obsolete, 'state':'prepared'}, indent=2).encode())
    if inventory(target) != baseline:
        raise ValueError('Installation changed during preparation; no payload changes made')
    completed = []
    try:
        for name in touched:
            path = target / name
            current = path.read_bytes() if path.is_file() else None
            if current != originals[name]:
                raise ValueError(f'Installation changed during commit: {name}')
            if name in payload:
                atomic_write(path, payload[name])
            else:
                path.unlink()  # Only entries owned by the verified previous release.
            completed.append(name)
            if fail_after is not None and len(completed) >= fail_after:
                raise RuntimeError('Injected installation failure')
        verified = verify_installation(target)
        expected = dict(baseline)
        for name in obsolete:
            expected.pop(name, None)
        for name, raw in payload.items():
            expected[name] = hashlib.sha256(raw).hexdigest()
            for parent in Path(name).parents:
                if parent.as_posix() != '.':
                    expected[parent.as_posix()] = None
        if inventory(target) != expected:
            raise ValueError('Installation inventory changed unexpectedly')
        if verify_activation is not None:
            if verify_activation(target, verified) is not True:
                raise RuntimeError('Release activation verification failed')
            if inventory(target) != expected:
                raise ValueError('Activation changed the installation inventory')
        atomic_write(backup / 'result.json', json.dumps({'state':'complete','release_id':verified['release_id']}).encode())
    except BaseException:
        for name in reversed(completed):
            if originals[name] is None:
                (target / name).unlink(missing_ok=True)
            else:
                atomic_write(target / name, originals[name])
        for path in sorted(target.rglob('*'), key=lambda value:len(value.parts), reverse=True):
            if path.is_dir() and path.relative_to(target).as_posix() not in baseline:
                try:
                    path.rmdir()
                except OSError:
                    pass  # Never remove concurrent or unknown content.
        if not existed:
            try:
                target.rmdir()
            except OSError:
                pass
        if inventory(target) != baseline:
            raise RuntimeError(f'Rollback needs review; retained recovery: {backup}')
        raise
    return {'release_id':verified['release_id'], 'changed_files':len(changes), 'obsolete_files':len(obsolete),
            'recovery':str(backup), 'restart_required':True, 'activation_verified':verify_activation is not None}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--package', type=Path, required=True)
    parser.add_argument('--target', type=Path, required=True)
    parser.add_argument('--rollback-root', type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(install(args.package, args.target, args.rollback_root)))


if __name__ == '__main__':
    main()
