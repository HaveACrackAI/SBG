"""Install the supplied starter catalogue into a NEW local folder, never a live library."""
import argparse
from contextlib import closing
import hashlib
import json
from pathlib import Path, PurePosixPath
import shutil
import sqlite3
import sys
import tempfile


def install(source, destination):
    source, destination = Path(source).resolve(), Path(destination).resolve()
    if destination.exists():
        raise ValueError('Choose a new folder. Existing personal libraries are never overwritten.')
    if 'dropbox' in [part.casefold() for part in destination.parts]:
        raise ValueError('Choose a local library folder outside Dropbox.')
    manifest = json.loads((source / 'asset-manifest.json').read_text(encoding='utf-8-sig'))
    materials = json.loads((source / 'materials.json').read_text(encoding='utf-8-sig'))['materials']
    paths = []
    seen = set()
    for row in manifest['files']:
        relative = row['path']
        path = PurePosixPath(relative)
        if (path.is_absolute() or '\\' in relative or ':' in relative or
                any(part in ('', '.', '..') for part in relative.split('/')) or
                relative.casefold() in seen):
            raise ValueError('Unsafe or duplicate starter asset path')
        seen.add(relative.casefold())
        actual = source / 'assets' / relative
        if actual.is_symlink() or not actual.resolve().is_relative_to(source / 'assets'):
            raise ValueError('Starter asset leaves its source folder')
        if hashlib.sha256(actual.read_bytes()).hexdigest() != row['sha256']:
            raise ValueError('Starter asset failed its checksum: ' + relative)
        paths.append((relative, actual))
    identities = [row['id'] for row in materials]
    if len(identities) != len(set(identities)):
        raise ValueError('Duplicate starter material IDs')
    for row in materials:
        for key in ('image_path', 'texture_path'):
            value = row.get(key)
            normalized = value.replace('\\', '/') if value else ''
            if normalized and (PurePosixPath(normalized).is_absolute() or ':' in normalized or '..' in normalized.split('/')):
                raise ValueError('A starter material points outside its library')
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='sbg-library-', dir=destination.parent) as temporary:
        staging = Path(temporary) / 'library'
        staging.mkdir()
        for relative, actual in paths:
            target = staging / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(actual, target)
        for row in manifest['files']:
            if hashlib.sha256((staging / row['path']).read_bytes()).hexdigest() != row['sha256']:
                raise ValueError('Copied starter asset failed its checksum')
        with closing(sqlite3.connect(staging / 'library.sqlite3')) as database, database:
            database.executescript('''
                CREATE TABLE materials (id TEXT PRIMARY KEY, origin TEXT NOT NULL, category TEXT NOT NULL, data TEXT NOT NULL);
                CREATE TABLE presets (id TEXT PRIMARY KEY, origin TEXT NOT NULL, category TEXT NOT NULL, data TEXT NOT NULL);
                PRAGMA user_version=1;
            ''')
            # The current adapter exposes editable AU starters through its personal-origin route.
            for row in materials:
                record = dict(row, origin='personal')
                database.execute('INSERT INTO materials VALUES (?,?,?,?)',
                    (record['id'], record['origin'], record.get('category', ''), json.dumps(record, allow_nan=False)))
            if database.execute('PRAGMA integrity_check').fetchone()[0] != 'ok':
                raise ValueError('Starter database integrity check failed')
        staging.rename(destination)
    return {'materials': len(materials), 'assets': len(paths), 'destination': str(destination)}


def configure_user(destination):
    if sys.platform != 'win32':
        raise ValueError('Automatic user configuration is supported only on Windows.')
    import winreg
    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, 'Environment') as environment:
        winreg.SetValueEx(environment, 'SBG_LIBRARY_STORE_ROOT', 0, winreg.REG_SZ, str(Path(destination).resolve()))
        winreg.SetValueEx(environment, 'SBG_LIBRARY_PATH', 0, winreg.REG_SZ, str(Path(destination).resolve()))
        winreg.SetValueEx(environment, 'SBG_PYTHON_EXE', 0, winreg.REG_SZ, sys.executable)
    return 'User environment saved. Sign out and back in before opening SketchUp.'


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=Path(__file__).resolve().parent / 'starter-library')
    parser.add_argument('--destination', type=Path, required=True)
    parser.add_argument('--configure-user', action='store_true', help='Save the library and this Python interpreter for the current Windows user.')
    args = parser.parse_args()
    result = install(args.source, args.destination)
    if args.configure_user:
        result['configuration'] = configure_user(args.destination)
    print(json.dumps(result, indent=2))
