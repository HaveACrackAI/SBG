"""Read explicitly marked metric openings from ruled, headed tables."""
import re


def opening_rows(page_texts, document, kind):
    records, pages = [], set()
    if document is None:
        return records, pages
    prefix = 'W' if kind == 'Window' else 'D'
    for number, text in page_texts:
        if not re.search(kind + r'\s+Schedule', text, re.I):
            continue
        page_records = []
        for table in document.pages[number - 1].find_tables():
            rows = table.extract()
            if not rows or not re.search(kind + r'\s+Schedule', ' '.join(str(v or '') for v in rows[0]), re.I):
                continue
            headers = next((row for row in rows[:5] if 'Height' in row and 'Width' in row), None)
            if headers is None:
                continue
            height, width = headers.index('Height'), headers.index('Width')
            # An explicitly marked table owns these rows even when a damaged
            # cell cannot be paired. Do not send its fragments to a loose parser.
            if any(re.fullmatch(prefix + r'\d+(?:\n' + prefix + r'\d+)*', str(row[0] or '').strip()) for row in rows if row):
                pages.add(number)
            for row in rows:
                if not row or not re.fullmatch(prefix + r'\d+(?:\n' + prefix + r'\d+)*', str(row[0] or '').strip()):
                    continue
                marks = row[0].strip().splitlines()
                heights = str(row[height] or '').splitlines()
                widths = str(row[width] or '').splitlines()
                if len(marks) != len(heights) or len(marks) != len(widths):
                    continue
                for mark, h, w in zip(marks, heights, widths):
                    if not all(re.fullmatch(r'(?:\d{1,3}(?:,\d{3})+|\d{3,5})', value.strip()) for value in (h, w)):
                        continue
                    record = dict(name=mark, level=None, room=None,
                        opening_height_mm=int(h.replace(',', '')), opening_width_mm=int(w.replace(',', '')),
                        head_height_mm=None, count=1, operation=None, model=None,
                        frame=None, glazing=None, source_pages=[number], review_state='unreviewed')
                    if kind == 'Door':
                        record = dict(mark=mark, opening_height_mm=record['opening_height_mm'],
                            opening_width_mm=record['opening_width_mm'], description='',
                            source_pages=[number], review_state='unreviewed')
                    page_records.append(record)
        if page_records:
            pages.add(number)
            unique = {}
            for record in page_records:
                key = record['name' if kind == 'Window' else 'mark']
                if key in unique and unique[key] != record:
                    unique[key] = None
                else:
                    unique.setdefault(key, record)
            records.extend(record for record in unique.values() if record is not None)
    unique = {}
    key_field = 'name' if kind == 'Window' else 'mark'
    for record in records:
        key = record[key_field]
        if key not in unique:
            unique[key] = record
        elif unique[key] is not None:
            existing = unique[key]
            if any(existing[field] != record[field] for field in ('opening_height_mm', 'opening_width_mm')):
                unique[key] = None
            else:
                existing['source_pages'] = sorted(set(existing['source_pages'] + record['source_pages']))
    return [record for record in unique.values() if record is not None], pages
