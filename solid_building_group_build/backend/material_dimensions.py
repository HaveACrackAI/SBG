"""Expose existing Framing section metadata as named numeric library fields."""
import argparse
import copy
import json
import math
from pathlib import Path
import re
import sqlite3


def mm(value):
    match = re.fullmatch(r'\s*(\d+(?:\.\d+)?)\s*(mm|cm|m|in|ft)\s*', str(value))
    if not match:
        return None
    number = float(match[1]) * {'mm': 1, 'cm': 10, 'm': 1000, 'in': 25.4, 'ft': 304.8}[match[2]]
    return number if math.isfinite(number) and number > 0 else None


def enrich(original):
    record = copy.deepcopy(original)
    if record.get('category') == 'Flooring/Decking':
        value = mm(record.get('meta', {}).get('floor/thickness'))
        if value is not None and record.get('thickness') in (None, ''):
            unit = record.get('dimension_units') or 'mm'
            if unit in ('mm', 'in'):
                record['thickness'] = value / (25.4 if unit == 'in' else 1)
                record['dimension_units'] = unit
                record['section_thickness_mm'] = value
                record['section_dimension_source'] = 'existing catalogue metadata'
        return record
    if record.get('category') != 'Framing':
        return record
    meta = record.get('meta', {})
    depth = width = thickness = None
    if 'timber/width' in meta:
        depth, width = mm(meta.get('timber/width')), mm(meta.get('timber/thickness'))
        thickness = width
    elif 'floor_truss/height' in meta:
        depth, width = mm(meta.get('floor_truss/height')), mm(meta.get('floor_truss/width'))
        thickness = mm(meta.get('floor_truss/thickness'))
    elif 'steel/diameter' in meta:
        depth = width = mm(meta['steel/diameter'])
    elif 'steel/height' in meta:
        depth, width = mm(meta.get('steel/height')), mm(meta.get('steel/width'))
        thickness = mm(meta.get('steel/thickness'))
    elif 'steel/width' in meta and 'steel/thickness' in meta:
        depth, width = mm(meta['steel/width']), mm(meta['steel/thickness'])
        thickness = width
    if depth is None or width is None:
        return record
    unit = record.get('dimension_units') or 'mm'
    if unit not in ('mm', 'in'):
        return record
    factor = 25.4 if unit == 'in' else 1
    values = {'section_depth_mm': depth, 'section_width_mm': width,
              'height': depth / factor, 'width': width / factor, 'dimension_units': unit}
    if thickness is not None:
        values.update(section_thickness_mm=thickness, thickness=thickness / factor)
    for source, destination in [('steel/diameter', 'section_diameter_mm'),
                                ('steel/web_thickness', 'section_web_thickness_mm'),
                                ('steel/flange_thickness', 'section_flange_thickness_mm')]:
        value = mm(meta.get(source))
        if value is not None:
            values[destination] = value
    for key, value in values.items():
        if record.get(key) is None or record.get(key) == '':
            record[key] = value
    if record != original:
        record['section_dimension_source'] = 'existing catalogue metadata'
    return record


def migrate(db_path, report_path, backup_path=None):
    database = Path(db_path).resolve()
    if 'dropbox' in [part.lower() for part in database.parts]:
        raise ValueError('Use the isolated local library database, not Dropbox')
    if not database.is_file():
        raise ValueError('The library database does not exist')
    changes, unresolved = [], []
    with sqlite3.connect(database) as connection:
        records = connection.execute('SELECT id, data FROM materials').fetchall()
        for identity, raw in records:
            old = json.loads(raw)
            new = enrich(old)
            if new != old:
                changes.append((identity, old, new))
            elif old.get('category') == 'Framing' and not new.get('section_depth_mm'):
                unresolved.append({'id': identity, 'name': old['name']})
        if backup_path:
            backup = Path(backup_path)
            if backup.exists():
                raise ValueError('Backup path already exists')
            with sqlite3.connect(backup) as saved:
                connection.backup(saved)
                if saved.execute('PRAGMA integrity_check').fetchone()[0] != 'ok':
                    raise ValueError('Library backup verification failed')
            for identity, old, new in changes:
                connection.execute('UPDATE materials SET data=? WHERE id=?',
                                   (json.dumps(new, allow_nan=False), identity))
    report = {'applied': bool(backup_path), 'updated': len(changes), 'unresolved': unresolved,
              'changes': [{'id': identity, 'name': old['name'],
                           'added': {key: value for key, value in new.items() if key not in old or old[key] != value}}
                          for identity, old, new in changes]}
    Path(report_path).write_text(json.dumps(report, indent=2), encoding='utf-8')
    return {key: report[key] for key in ('applied', 'updated', 'unresolved')}


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--db', required=True)
    parser.add_argument('--report', required=True)
    parser.add_argument('--backup')
    args = parser.parse_args()
    print(json.dumps(migrate(args.db, args.report, args.backup)))
