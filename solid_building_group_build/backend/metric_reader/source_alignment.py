"""Restore only metric packet coordinates before the approved guide calculation."""
import json
import sys
from pathlib import Path

BACKEND=Path(__file__).resolve().parent.parent
sys.path.insert(0,str(BACKEND))
from metric_reader.frame_handoff import restore_source_architecture
from unit_plan_alignment import prepare_single,refine


def main():
    request=json.load(sys.stdin)
    try:
        packet=restore_source_architecture(request['packet'],reset_review=bool(request.get('prepare_single')))
        result=prepare_single(packet) if request.get('prepare_single') else refine(packet,request['area_id'],request['guide'])
    except ValueError as error:
        result={'error':str(error)}
    Path(request['result_path']).write_text(json.dumps(result,allow_nan=False),encoding='utf-8')
    return 0


if __name__=='__main__':
    raise SystemExit(main())
