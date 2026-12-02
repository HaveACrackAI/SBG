"""Isolate a coherent character row within an already selected upright text crop."""
import numpy as np
from PIL import Image,ImageOps

def prepare_character_row(image):
    import cv2
    image=image.convert('RGB');pixels=np.asarray(image.convert('L'))
    binary=(pixels<180).astype('uint8')
    count,labels,stats,centres=cv2.connectedComponentsWithStats(binary,8)
    glyphs=[]
    for x,y,w,h,area in stats[1:]:
        # Fragments of neighbouring rows clipped by the detector's crop are
        # not complete glyphs and must not outvote the intended character row.
        if x <= 1 or y <= 1 or x+w >= image.width-1 or y+h >= image.height-1:
            continue
        if h>=4 and area>=4 and .08<=w/h<=1.8:
            glyphs.append((int(x),int(y),int(w),int(h)))
    bands=[]
    for candidate in glyphs:
        x,y,w,h=candidate;cy=y+h/2
        band=[g for g in glyphs if abs(g[1]+g[3]/2-cy)<=max(2,h*.35) and .55<=g[3]/h<=1.8]
        if len(band)>=3:bands.append(band)
    if not bands:return image,{'changed':False,'reason':'No unambiguous character row'}
    bands.sort(key=lambda band:(len(band),sum(g[2]*g[3] for g in band)),reverse=True)
    chosen=bands[0]
    # Competing distinct text rows must remain visible to the recognizer.
    if any(set(other)!=set(chosen) and len(other)==len(chosen) for other in bands[1:]):
        return image,{'changed':False,'reason':'Competing character rows'}
    x0=min(g[0] for g in chosen);y0=min(g[1] for g in chosen)
    x1=max(g[0]+g[2] for g in chosen);y1=max(g[1]+g[3] for g in chosen)
    prepared=ImageOps.expand(image.crop((x0,y0,x1,y1)),border=max(4,round((y1-y0)*.2)),fill='white')
    return prepared,{'changed':True,'bbox_pixels':[x0,y0,x1,y1],'components':len(chosen)}
