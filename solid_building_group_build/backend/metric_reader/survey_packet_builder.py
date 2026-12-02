"""Enrich the approved metric survey packet without replacing its text or terrain rules."""
import contextlib
import importlib.util
import io
import json
import sys
from pathlib import Path

import pdfplumber
from document_reader import recover_parcel_words

BACKEND = Path(__file__).resolve().parent.parent
sys.path.append(str(BACKEND))
from shared_linework.drawing_linework import collect_linework


def enrich(packet, pdf, output):
    with pdfplumber.open(str(pdf)) as document:
        for page in packet['pages']:
            evidence = collect_linework(pdf, page['page'], document.pages[page['page'] - 1],
                                       output / 'drawing-linework', page['role'])
            if evidence is not None:
                page['linework_evidence'] = evidence
    packet['import_engine'] = {'id': 'metric', 'version': 'reader-1'}
    packet['source']['reader'] = 'SBG Metric Reader'
    packet['source']['reader_evidence'] = {'survey_text_and_terrain': 'approved_metric_parser',
                                           'linework': 'shared_vector_raster_extractor'}
    return packet


def main():
    specification = importlib.util.spec_from_file_location('approved_metric_packet_builder', BACKEND / 'drawing_packet_builder.py')
    approved = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(approved)
    # Keep the proven native/scanned text path and all source positions intact.
    with contextlib.redirect_stdout(io.StringIO()):
        result = approved.main(recover_contour_words=recover_parcel_words)
    if result:
        return result
    pdf, output = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    packet_path = output / 'sbg-drawing-packet.json'
    packet = enrich(json.loads(packet_path.read_text(encoding='utf-8')), pdf, output)
    from metric_reader.symbol_evidence import enrich_symbols
    enrich_symbols(packet, pdf, output, approved.find_ocr_python())
    packet_path.write_text(json.dumps(packet, indent=2, allow_nan=False), encoding='utf-8')
    print(json.dumps({'packet_path': str(packet_path), 'levels': len(packet['levels']),
                      'windows': len(packet['window_schedule'])}))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
