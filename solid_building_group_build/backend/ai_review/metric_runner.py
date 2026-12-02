"""Enhanced optional AI review using the frozen metric import modules unchanged."""
import sys
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import ai_packet_runner as runner
from ai_review.policy import augment_report,add_survey_crops,unresolved_evidence,capabilities
original_report=runner.final_report
original_sources=runner.prepare_sources
original_validate=runner.validate_packet
original_correction=runner.correction_inputs
original_complete=runner.complete_survey
latest={}
def validate_packet(original,candidate):
    previous={area['id']:area for area in original.get('plan_areas',[])}
    for area in candidate.get('plan_areas',[]):
        if area.get('id') in previous and any(area.get(key)!=previous[area['id']].get(key) for key in ('site_alignment','alignment_state','rough_alignment_guide')):
            raise ValueError('AI changed protected plan alignment; return source evidence instead')
    for key in ('site_registration','shared_registration'):
        if original.get(key)!=candidate.get(key):raise ValueError('Host calculation is required for registration changes')
    result=original_validate(original,candidate)
    latest[str(result.get('source',{}).get('pdf_path'))]=result
    return result
def final_report(report,packets,failures):return augment_report(original_report(report,packets,failures),packets)
def prepare_sources(packets,selected,root):
    images,sources=original_sources(packets,selected,root)
    return add_survey_crops(packets,images,sources,root)
runner.final_report=final_report;runner.prepare_sources=prepare_sources;runner.validate_packet=validate_packet
def correction_inputs(request,sources,images,failures):
    retry,selected=original_correction(request,sources,images,failures)
    packets={kind:latest.get(str(packet.get('source',{}).get('pdf_path')),packet) for kind,packet in request['packets'].items()}
    selected,evidence=add_survey_crops(packets,selected,retry['source_page_evidence'],Path(selected[0]).parent if selected else Path.cwd())
    retry['source_page_evidence']=evidence
    return retry,selected
runner.correction_inputs=correction_inputs
def complete_survey(packets,geometry,sources):
    return original_complete(packets,geometry,sources)+[row['requirement']+': '+row['reason'] for row in unresolved_evidence(packets)]
runner.complete_survey=complete_survey
if __name__=='__main__':
    import argparse
    parser=argparse.ArgumentParser();parser.add_argument('request');parser.add_argument('output');parser.add_argument('--codex',required=True);args=parser.parse_args()
    import json
    request_path=Path(args.request);request=json.loads(request_path.read_text(encoding='utf-8-sig'))
    request['host_evidence_failures']=unresolved_evidence(request['packets'])
    request['host_source_recovery_instructions']=capabilities()
    request['source_recovery_tools']={'field':'terrain_evidence.recovery_guidance',
        'value_schema':{'reason':'source text to reread','regions':[{'page':'existing survey page','bounds_pdf_points':['left','top','right','bottom']}]},
        'limits':'At most four original-PDF top-left rectangles, each <=35% page. Source crops are attached on retry; frozen metric host validates any subsequent proposals. Do not change confirmed plan alignment or guess transforms.'}
    derived=request_path.with_name(request_path.stem+'-source-tools.json');derived.write_text(json.dumps(request),encoding='utf-8')
    runner.run(derived,args.output,args.codex)
