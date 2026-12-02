"""Preserve metric registration; return the established packet format."""
import json
import subprocess
import sys
from pathlib import Path

BACKEND=Path(__file__).resolve().parent.parent
sys.path.insert(0,str(BACKEND))
from metric_reader.frame_handoff import restore_source_architecture,canonical_registered_packet


def main():
    architectural,survey_path,output=map(Path,sys.argv[1:])
    packet=json.loads(architectural.read_text(encoding='utf-8'))
    survey=json.loads(survey_path.read_text(encoding='utf-8'))
    source=restore_source_architecture(packet) if packet.get('dwelling_mode')=='single' else packet
    source_path=output.with_suffix('.source-frame.json')
    source_path.write_text(json.dumps(source,allow_nan=False),encoding='utf-8')
    script=BACKEND/('single_dwelling_registration.py' if packet.get('dwelling_mode')=='single' else 'site_registration_builder.py')
    subprocess.run([sys.executable,str(script),str(source_path),str(survey_path),str(output)],check=True,
                   creationflags=getattr(subprocess,'CREATE_NO_WINDOW',0))
    registered=json.loads(output.read_text(encoding='utf-8'))
    result=canonical_registered_packet(registered,survey,output.parent)
    output.write_text(json.dumps(result,indent=2,allow_nan=False),encoding='utf-8')
    return 0


if __name__=='__main__':
    raise SystemExit(main())
