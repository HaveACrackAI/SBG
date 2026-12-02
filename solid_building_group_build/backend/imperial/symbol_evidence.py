"""Attach Imperial template candidates; never replace dimensions or geometry."""
import json
import subprocess
import uuid
from pathlib import Path

import pypdfium2 as pdfium


def enrich_symbols(packet, pdf, output, python):
    library = Path(__file__).with_name('symbol_templates')
    matcher = Path(__file__).parent.parent / 'metric_reader' / 'symbol_recognition.py'

    def status(value, reason):
        for page in packet['pages']:
            page['symbol_evidence'] = {'page': page['page'], 'candidates': [],
                                       'status': value, 'reason': reason}
        return packet

    if not python or not (library / 'examples.jsonl').is_file() or not matcher.is_file():
        return status('unavailable', 'Imperial symbol templates or recognition runtime unavailable')
    folder = Path(output) / 'symbol-recognition'
    try:
        folder.mkdir(parents=True, exist_ok=True)
        jobs = []
        with pdfium.PdfDocument(str(pdf)) as document:
            for info in packet['pages']:
                page = document[info['page'] - 1]
                try:
                    path = folder / f"page-{info['page']}.png"
                    page.render(scale=2).to_pil().save(path)
                    jobs.append({'page': info['page'], 'image': str(path)})
                finally:
                    page.close()
        result = folder / f'candidates-{uuid.uuid4().hex}.json'
        # Never accept an earlier run's result after an incomplete worker run.
        request = folder / 'request.json'
        request.write_text(json.dumps({'library': str(library), 'pages': jobs,
                                       'result': str(result)}), encoding='utf-8')
        run = subprocess.run([str(python), str(matcher), str(request)], capture_output=True,
                             text=True, timeout=120,
                             creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
        if run.returncode:
            return status('failed', 'Imperial symbol matching failed; text and linework retained')
        matches = json.loads(result.read_text(encoding='utf-8'))
        by_page = {row['page']: row for row in matches}
        if len(by_page) != len(jobs) or set(by_page) != {job['page'] for job in jobs}:
            raise ValueError('Symbol result page mismatch')
        for row in matches:
            if row.get('coordinate_frame') != 'rendered_page_normalised':
                raise ValueError('Symbol result coordinate frame mismatch')
            if row.get('status') not in {'review_required', 'no_confident_match'}:
                raise ValueError('Invalid symbol result status')
            for candidate in row['candidates']:
                if candidate.get('review_state') != 'unreviewed' or candidate.get('source_context_required') is not True:
                    raise ValueError('Symbol candidate must remain unreviewed')
        for page in packet['pages']:
            page['symbol_evidence'] = by_page[page['page']]
        return packet
    except (OSError, ValueError, KeyError, TypeError, pdfium.PdfiumError, subprocess.TimeoutExpired):
        return status('failed', 'Imperial symbol matching incomplete; text and linework retained')
