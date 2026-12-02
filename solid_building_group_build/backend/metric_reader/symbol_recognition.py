"""Metric symbol candidates from the locally verified image library."""
import hashlib
import json
from pathlib import Path
import cv2
import numpy as np


def ink(image):
    gray=cv2.cvtColor(image,cv2.COLOR_RGB2GRAY) if image.ndim==3 else image
    # Local contrast keeps coloured ink and removes grey thumbnail backgrounds.
    mask=(gray < min(190, int(np.percentile(gray,90))-30)).astype('uint8')
    return mask


def shape(mask):
    ys,xs=np.nonzero(mask)
    if len(xs)<8:return None
    mask=mask[ys.min():ys.max()+1,xs.min():xs.max()+1]
    h,w=mask.shape
    size=(max(1,round(w*60/max(w,h))),max(1,round(h*60/max(w,h))))
    small=cv2.resize(mask,size,interpolation=cv2.INTER_NEAREST)
    result=np.zeros((64,64),dtype='uint8'); y=(64-size[1])//2;x=(64-size[0])//2
    result[y:y+size[1],x:x+size[0]]=small
    return result,w/h


def library(root):
    from PIL import Image
    templates=[]
    for line in (root/'examples.jsonl').read_text(encoding='utf-8').splitlines():
        row=json.loads(line)
        if row.get('kind')!='symbol' or not row.get('symbol_class'):continue
        path=Path(row['path'].replace('\\','/'))
        if not path.is_absolute():
            path=root/path if (root/path).is_file() else root.parents[1]/path
        expected=row.get('sha256') or row.get('image_sha256')
        if not expected or hashlib.sha256(path.read_bytes()).hexdigest()!=expected:
            raise ValueError('A metric symbol reference changed without label verification: '+row['id'])
        with Image.open(path) as source:
            pixels=np.array(source.convert('RGB'))
        mask=ink(pixels)
        # RMIT teaching panels have a decorative frame, not part of the symbol.
        if row['id'].startswith('rmit-'):
            margin=max(2,round(min(mask.shape)*.08));mask[:margin]=0;mask[-margin:]=0;mask[:,:margin]=0;mask[:,-margin:]=0
        angles=range(0,360,15) if row['symbol_class']=='north_arrow' else range(0,360,90)
        for angle in angles:
            if angle%90==0:
                rotated=np.rot90(mask,angle//90)
            else:
                h,w=mask.shape;side=int(np.ceil(np.hypot(w,h)))+4
                matrix=cv2.getRotationMatrix2D((w/2,h/2),angle,1)
                matrix[:,2]+=[(side-w)/2,(side-h)/2]
                rotated=cv2.warpAffine(mask,matrix,(side,side),flags=cv2.INTER_NEAREST)
            value=shape(rotated)
            if value:templates.append((row,value,angle))
    return templates


def classify(mask,templates):
    value=shape(mask)
    if value is None:return None
    sample,aspect=value; scores={}
    for row,(reference,ratio),angle in templates:
        if abs(np.log(aspect/ratio))>.12:continue
        # Symmetric stroke agreement; one-pixel tolerance is for rasterisation.
        a=cv2.dilate(reference,np.ones((3,3),np.uint8));b=cv2.dilate(sample,np.ones((3,3),np.uint8))
        score=float(((sample*a).sum()/sample.sum()+(reference*b).sum()/reference.sum())/2)
        overlap=float((sample*reference).sum()/np.maximum(sample,reference).sum())
        if overlap<.7:continue
        score=(score+overlap)/2
        label=row['symbol_class']
        if score>scores.get(label,(-1,None,None))[0]:scores[label]=(score,row,angle)
    ranked=sorted(scores.items(),key=lambda x:x[1][0],reverse=True)
    if not ranked:return None
    label,(score,row,angle)=ranked[0]
    if score<.88 or len(ranked)>1 and score-ranked[1][1][0]<.035:return None
    return {'symbol_class':label,'similarity':round(score,4),'reference_id':row['id'],
            'rotation_degrees':angle,'review_state':'unreviewed','method':'verified_image_shape_match',
            'source_context_required':True,'reference_sha256':row.get('sha256') or row.get('image_sha256'),
            'source_url':row.get('url') or row.get('source_url'),
            'reference_quality':row.get('quality','verified_reference')}


def recognise(image,templates):
    mask=ink(image)
    boxes=set()
    for size in (3,9,17):
        joined=cv2.morphologyEx(mask,cv2.MORPH_CLOSE,np.ones((size,size),np.uint8))
        _,_,stats,_=cv2.connectedComponentsWithStats(joined,8)
        for x,y,w,h,area in stats[1:]:
            if min(w,h)>=8 and max(w,h)<=max(mask.shape)*.35 and area>=20:
                boxes.add((int(x),int(y),int(w),int(h)))
    results=[]
    for x,y,w,h in sorted(boxes):
        match=classify(mask[y:y+h,x:x+w],templates)
        if match:
            match['box_pixels']=[int(x),int(y),int(x+w),int(y+h)];results.append(match)
    kept=[]
    for row in sorted(results,key=lambda r:r['similarity'],reverse=True):
        a,b,c,d=row['box_pixels']
        def overlaps(other):
            x,y,u,v=other['box_pixels']
            intersection=max(0,min(c,u)-max(a,x))*max(0,min(d,v)-max(b,y))
            return intersection/min((c-a)*(d-b),(u-x)*(v-y))>.7
        if not any(overlaps(other) for other in kept):kept.append(row)
    return kept


def main():
    import sys
    from PIL import Image
    request=json.loads(Path(sys.argv[1]).read_text(encoding='utf-8'))
    root=Path(request['library'])
    templates=library(root);result=[]
    reference_hash=hashlib.sha256((root/'examples.jsonl').read_bytes()).hexdigest()
    for page in request['pages']:
        with Image.open(page['image']) as source:
            image=np.array(source.convert('RGB'))
        rows=recognise(image,templates)
        for row in rows:
            x0,y0,x1,y1=row['box_pixels'];h,w=image.shape[:2]
            row['box_normalised']=[x0/w,y0/h,x1/w,y1/h]
        result.append({'page':page['page'],'coordinate_frame':'rendered_page_normalised',
                       'reference_set_sha256':reference_hash,
                       'usable_symbol_references':len({row['id'] for row,_,_ in templates}),
                       'candidates':rows,'status':'review_required' if rows else 'no_confident_match'})
    Path(request['result']).write_text(json.dumps(result),encoding='utf-8')

if __name__=='__main__':main()
