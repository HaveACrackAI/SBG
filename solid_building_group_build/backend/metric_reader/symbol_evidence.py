"""Attach source-positioned symbol candidates without changing approved packet fields."""
import json
import subprocess
from pathlib import Path
import pypdfium2 as pdfium


def enrich_symbols(packet,pdf,output,python):
    library=Path(__file__).with_name('symbol_templates')
    if not python or not (library/'examples.jsonl').is_file():
        for page in packet['pages']:
            page['symbol_evidence']={'page':page['page'],'candidates':[],
                                     'status':'unavailable','reason':'Metric symbol library or recognition runtime unavailable'}
        return packet
    folder=Path(output)/'symbol-recognition';folder.mkdir(parents=True,exist_ok=True)
    jobs=[]
    with pdfium.PdfDocument(str(pdf)) as document:
        for info in packet['pages']:
            page=document[info['page']-1]
            image=page.render(scale=2).to_pil();path=folder/f"page-{info['page']}.png";image.save(path)
            jobs.append({'page':info['page'],'image':str(path)})
            page.close()
    result=folder/'candidates.json';request=folder/'request.json'
    request.write_text(json.dumps({'library':str(library),'pages':jobs,'result':str(result)}),encoding='utf-8')
    run=subprocess.run([str(python),str(Path(__file__).with_name('symbol_recognition.py')),str(request)],
                       capture_output=True,text=True,creationflags=getattr(subprocess,'CREATE_NO_WINDOW',0))
    if run.returncode:
        for page in packet['pages']:
            page['symbol_evidence']={'page':page['page'],'candidates':[],
                                     'status':'failed','reason':run.stderr[-1000:]}
        return packet
    matches={row['page']:row for row in json.loads(result.read_text(encoding='utf-8'))}
    for page in packet['pages']:
        page['symbol_evidence']=matches[page['page']]
    return packet
