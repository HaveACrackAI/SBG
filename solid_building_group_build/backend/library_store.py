"""Local library store. One JSON request on stdin; one JSON response on stdout.

Every request supplies db_path explicitly. No catalogue or model is changed.
"""
import copy
from contextlib import closing
import json
import math
import ntpath
from pathlib import PurePosixPath
import sqlite3
import sys
import uuid
from pathlib import Path


def validate(record):
    if not isinstance(record, dict) or not str(record.get('name', '')).strip():
        raise ValueError('A name is required')
    for key in ('length', 'width', 'height', 'thickness', 'length_mm', 'width_mm', 'height_mm', 'diameter_mm'):
        value = record.get(key)
        if value is not None and (isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value <= 0):
            raise ValueError(key + ' must be a positive number')
    if record.get('section_shape') == 'round' and record.get('diameter_mm') is None:
        raise ValueError('A round section requires a diameter')
    cost = record.get('cost')
    if cost is not None and (isinstance(cost, bool) or not isinstance(cost, (int, float)) or not math.isfinite(cost) or cost < 0):
        raise ValueError('cost must be a non-negative number or null')
    for key in ('image_path', 'texture_path'):
        value = record.get(key)
        if value:
            if not isinstance(value, str):
                raise ValueError(key + ' must be a relative path')
            path = value.replace('\\', '/')
            if ntpath.splitdrive(path)[0] or path.startswith('/') or '..' in PurePosixPath(path).parts:
                raise ValueError(key + ' must stay inside the library')


def initialize(conn):
    conn.executescript('''
        CREATE TABLE IF NOT EXISTS materials (
            id TEXT PRIMARY KEY, origin TEXT NOT NULL, category TEXT NOT NULL,
            data TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS presets (
            id TEXT PRIMARY KEY, origin TEXT NOT NULL, category TEXT NOT NULL,
            data TEXT NOT NULL);
        PRAGMA user_version = 1;
    ''')


def put(conn, table, record):
    conn.execute('INSERT INTO ' + table + ' VALUES (?, ?, ?, ?) '
                 'ON CONFLICT(id) DO UPDATE SET origin=excluded.origin, category=excluded.category, data=excluded.data',
                 (record['id'], record['origin'], record.get('category', ''), json.dumps(record, allow_nan=False)))


def fetch(conn, table, identity):
    row = conn.execute('SELECT data FROM ' + table + ' WHERE id=?', (identity,)).fetchone()
    return json.loads(row[0]) if row else None


def save(conn, table, incoming):
    record = copy.deepcopy(incoming)
    validate(record)
    old = fetch(conn, table, record.get('id', ''))
    if old and old['origin'] != 'personal':
        record['source_id'] = old['id']
        record['id'] = str(uuid.uuid4())
    elif not old:
        record['id'] = str(uuid.uuid4())
    record['origin'] = 'personal'
    if table == 'presets':
        specification = record.get('specification', record)
        if not isinstance(specification, dict):
            raise ValueError('specification must be an object')
        assembly = specification.get('assembly', specification)
        if not isinstance(assembly, dict):
            raise ValueError('assembly must be an object')
        layers = assembly.get('layers', [])
        components = assembly.get('components', {})
        if not isinstance(layers, list) or not isinstance(components, (dict, list)):
            raise ValueError('layers must be an array and components a record or array')
        for item in layers + (components if isinstance(components, list) else []):
            if not isinstance(item, dict):
                raise ValueError('Each layer or component must be an object')
            if item.get('thickness_mm') is not None:
                value = item['thickness_mm']
                if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
                    raise ValueError('Layer thickness_mm must be non-negative')
            if item.get('thickness') is not None:
                validate(dict(item, name=item.get('name') or 'Layer'))
    put(conn, table, record)
    return record


def execute(request):
    command = request.get('command')
    commands = {'init', 'import_catalogue', 'list', 'get', 'save_material', 'delete_material', 'list_presets', 'save_preset'}
    if command not in commands:
        raise ValueError('Unknown command')
    db_path = request.get('db_path')
    if not isinstance(db_path, str) or not db_path.strip():
        raise ValueError('db_path is required')
    read_only = request.get('read_only', False)
    if read_only and command not in ('list', 'get', 'list_presets'):
        raise ValueError('read_only supports listing and reading only')
    connection = sqlite3.connect(Path(db_path).resolve().as_uri() + '?mode=ro', uri=True) if read_only else sqlite3.connect(db_path)
    with closing(connection) as conn, conn:
        if not read_only:
            initialize(conn)
        if command == 'init':
            return {'schema_version': 1}
        if command == 'import_catalogue':
            records = request.get('materials', request.get('catalogue', {}).get('materials', []))
            if not isinstance(records, list):
                raise ValueError('materials must be an array')
            count = 0
            for item in records:
                record = copy.deepcopy(item)
                validate(record)
                if not isinstance(record.get('id'), str) or not record['id']:
                    raise ValueError('Imported material requires its original id')
                if fetch(conn, 'materials', record['id']):
                    continue
                record['origin'] = 'imported'
                put(conn, 'materials', record)
                count += 1
            return {'imported': count}
        table = 'presets' if command in ('list_presets', 'save_preset') else 'materials'
        if command in ('save_material', 'save_preset'):
            return save(conn, table, request.get('record', {}))
        if command == 'get':
            return fetch(conn, table, request.get('id', ''))
        if command == 'delete_material':
            record = fetch(conn, 'materials', request.get('id', ''))
            if not record:
                raise ValueError('Material not found')
            record['deleted'] = True
            put(conn, 'materials', record)
            return {'id': record['id'], 'deleted': True}
        where, params = [], []
        for key in ('origin', 'category'):
            if request.get(key):
                where.append(key + '=?')
                params.append(request[key])
        query = 'SELECT data FROM ' + table + (' WHERE ' + ' AND '.join(where) if where else '') + ' ORDER BY id'
        rows = [json.loads(row[0]) for row in conn.execute(query, params)]
        search = str(request.get('search', '')).casefold()
        return [row for row in rows if (request.get('include_deleted') or not row.get('deleted')) and (not search or search in json.dumps(row, ensure_ascii=False).casefold())]


def main():
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument('--response-file')
    args = parser.parse_args()
    code = 0
    try:
        result = execute(json.load(sys.stdin))
        response = {'ok': True, 'result': result}
    except (ValueError, TypeError, AttributeError, sqlite3.Error, OSError) as error:
        response = {'ok': False, 'error': str(error)}
        code = 1
    output = json.dumps(response, ensure_ascii=False, allow_nan=False)
    if args.response_file:
        Path(args.response_file).write_text(output, encoding='utf-8')
    else:
        print(output)
    return code


if __name__ == '__main__':
    sys.exit(main())
