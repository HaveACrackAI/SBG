"""Single-pass OCR for explicitly selected source regions; no font-code guessing."""
import json,sys
from rapidocr_onnxruntime import RapidOCR
from ocr_coordinates import unrotate_point
engine=RapidOCR(intra_op_num_threads=2,inter_op_num_threads=1)
results=[]
for job in json.load(open(sys.argv[1],encoding='utf-8')):
    from PIL import Image
    image=Image.open(job['path']); iw,ih=image.size; x0,y0,x1,y1=job['bounds']; sw,sh=job['sheet_size']
    angle=int(job.get('rotation_degrees') or 0)
    source_path=job['path']
    if angle:
        from pathlib import Path
        rotated_path=Path(source_path).with_name(Path(source_path).stem+f'-rotated-{angle}.png')
        image.rotate(angle,expand=True).save(rotated_path);source_path=str(rotated_path)
    mode=job.get('mode','ocr')
    if mode=='detect':rows,_=engine(source_path,use_det=True,use_cls=False,use_rec=False)
    elif mode=='recognize':
        from text_crop_preparation import prepare_character_row
        from pathlib import Path
        upright=image.rotate(angle,expand=True) if angle else image
        prepared,metadata=prepare_character_row(upright)
        if metadata.get('changed'):
            prepared_path=Path(source_path).with_name(Path(source_path).stem+'-character-row.png')
            prepared.save(prepared_path);source_path=str(prepared_path)
        rows,_=engine(source_path,use_det=False,use_cls=True,use_rec=True)
    else:rows,_=engine(source_path)
    items=[]
    if mode=='detect':
        rows=[(box,'',1.0) for box in (rows or [])]
    elif mode=='recognize':
        rw,rh=image.rotate(angle,expand=True).size if angle else image.size
        rows=[([[0,0],[rw,0],[rw,rh],[0,rh]],row[0],row[1]) for row in (rows or [])]
    for box,text,confidence in rows or []:
        if confidence<.72: continue
        original=[unrotate_point(float(x),float(y),angle,iw,ih) for x,y in box]
        points=[[x0+x/iw*(x1-x0),y0+y/ih*(y1-y0)] for x,y in original]
        items.append({'text':str(text),'confidence':float(confidence),'source':'ocr_detection' if mode=='detect' else 'ocr','box_points':points,'box':points,'x':sum(p[0] for p in points)/len(points)/sw,'y':sum(p[1] for p in points)/len(points)/sh})
    results.append({'page':job['page'],'text':'\n'.join(x['text'] for x in items),'items':items,'rotation_degrees':angle})
    print(job['stage'],job['page'],len(items),flush=True)
    with open(sys.argv[2]+'.partial','w',encoding='utf-8') as f: json.dump(results,f,ensure_ascii=True)
with open(sys.argv[2],'w',encoding='utf-8') as f: json.dump(results,f,ensure_ascii=True)
