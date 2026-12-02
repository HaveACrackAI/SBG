"""Recover image line evidence only when a PDF has no native survey geometry."""
import json
import math
import subprocess
from pathlib import Path


def recover(image_path, page_points, output_path, source_pdf=None, page_number=1):
    from drawing_packet_builder import find_ocr_python
    python = find_ocr_python()
    if python is None:
        raise RuntimeError('The installed image reader is required for raster survey recovery')
    request = {'image':str(image_path),'page_points':list(page_points),'output':str(output_path),
               'source':str(source_pdf or ''),'page':page_number}
    process = subprocess.run([str(python),str(Path(__file__)),'--worker'],
        input=json.dumps(request),text=True,capture_output=True,timeout=120,
        creationflags=getattr(subprocess,'CREATE_NO_WINDOW',0))
    if process.returncode:
        raise RuntimeError('Raster line recovery failed: '+process.stderr[-500:])
    return json.loads(Path(output_path).read_text(encoding='utf-8'))


def recover_pdf(pdf_path, page_number, image_path, output_path):
    import pypdfium2 as pdfium
    document = pdfium.PdfDocument(str(pdf_path))
    page = document[page_number-1]
    size = page.get_size()
    bitmap = page.render(scale=3)
    image = bitmap.to_pil()
    try:
        image.save(image_path)
    finally:
        image.close();bitmap.close();page.close();document.close()
    return recover(image_path,size,output_path,str(pdf_path),page_number)


def refine_ring(vertices, page_points, segments, search_distance=4):
    """Refine a rough ring against detected strokes; never fit to a target area."""
    points = [(p[0]*page_points[0],p[1]*page_points[1]) for p in vertices]
    lines = []
    for a,b in zip(points,points[1:]+points[:1]):
        length = math.dist(a,b)
        if length < 1:
            raise ValueError('Boundary hint has a zero-length edge')
        ux,uy = (b[0]-a[0])/length,(b[1]-a[1])/length
        nx,ny = -uy,ux
        candidates = []
        for c,d in segments:
            span = math.dist(c,d)
            if span < 2 or abs(((d[0]-c[0])*ux+(d[1]-c[1])*uy)/span) < .999:
                continue
            middle = ((c[0]+d[0])/2,(c[1]+d[1])/2)
            along = (middle[0]-a[0])*ux+(middle[1]-a[1])*uy
            distance = (middle[0]-a[0])*nx+(middle[1]-a[1])*ny
            if .05*length < along < .95*length and abs(distance)<search_distance:
                candidates.append((distance,span,c,d))
        if not candidates:
            raise ValueError('No supporting raster line near a boundary-hint edge')
        # Cluster collinear fragments; choose source support rather than printed-area fit.
        best = max(candidates,key=lambda row:sum(r[1] for r in candidates if abs(r[0]-row[0])<.3)/(1+abs(row[0])*.15))
        selected = [r for r in candidates if abs(r[0]-best[0])<.3]
        support = sum(r[1] for r in selected)
        if support < length*.25:
            raise ValueError('Boundary edge has insufficient raster support')
        weighted = [(p,r[1]) for r in selected for p in r[2:]]
        total = sum(w for p,w in weighted)
        cx = sum(p[0]*w for p,w in weighted)/total
        cy = sum(p[1]*w for p,w in weighted)/total
        xx = sum(w*(p[0]-cx)**2 for p,w in weighted)
        yy = sum(w*(p[1]-cy)**2 for p,w in weighted)
        xy = sum(w*(p[0]-cx)*(p[1]-cy) for p,w in weighted)
        angle = .5*math.atan2(2*xy,xx-yy)
        dx,dy = math.cos(angle),math.sin(angle)
        lines.append((cx,cy,dx,dy))
    corners = []
    for previous,current in zip(lines[-1:]+lines[:-1],lines):
        ax,ay,ux,uy = previous;bx,by,vx,vy = current
        determinant = ux*vy-uy*vx
        if abs(determinant)<.01:
            raise ValueError('Boundary hint includes parallel adjoining edges')
        distance = ((bx-ax)*vy-(by-ay)*vx)/determinant
        corners.append([ax+distance*ux,ay+distance*uy])
    return corners


def worker(request):
    import cv2
    pixels = cv2.imread(request['image'])
    if pixels is None:
        raise ValueError('The survey image is unavailable')
    grey = cv2.cvtColor(pixels,cv2.COLOR_BGR2GRAY)
    # Retain coloured title boundaries too; feature classification happens afterward.
    detected = cv2.createLineSegmentDetector(cv2.LSD_REFINE_STD).detect(grey)[0]
    height,width = grey.shape
    sx,sy = request['page_points'][0]/width,request['page_points'][1]/height
    segments = []
    for x1,y1,x2,y2 in ([] if detected is None else detected.reshape(-1,4)):
        a,b = [float(x1)*sx,float(y1)*sy],[float(x2)*sx,float(y2)*sy]
        if math.dist(a,b)>=2:
            segments.append([a,b])
    result = {'method':'raster_line_segment_detection','status':'review_required',
        'source':request.get('source',''),'page':request.get('page',1),
        'page_points':request['page_points'],'image_pixels':[width,height],
        'clip_points':[0,0,*request['page_points']],
        'coordinate_system':'pdf_top_left_points','segments':segments,
        'limitations':['Detected strokes include title, easement and annotation lines; classify before geometry use.']}
    with Path(request['output']).open('w',encoding='utf-8') as output:
        json.dump(result,output)


if __name__=='__main__':
    import sys
    worker(json.load(sys.stdin))
