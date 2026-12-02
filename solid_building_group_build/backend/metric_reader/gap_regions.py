"""Pure positioned evidence and uncovered text-region selection; imperial only."""
import re
BAD=re.compile(r'\(cid:\d+\)|[\x00-\x08\x0b\x0c\x0e-\x1f\ufffd]')
def bounds(item):
 pts=item['box_points'];return min(p[0] for p in pts),min(p[1] for p in pts),max(p[0] for p in pts),max(p[1] for p in pts)
def overlap(a,b):return max(0,min(a[2],b[2])-max(a[0],b[0]))*max(0,min(a[3],b[3])-max(a[1],b[1]))
def area(a):return max(0,a[2]-a[0])*max(0,a[3]-a[1])
def covered_area(box,items):
 rectangles=[]
 for item in items:
  b=bounds(item);r=(max(box[0],b[0]),max(box[1],b[1]),min(box[2],b[2]),min(box[3],b[3]))
  if area(r)>0:rectangles.append(r)
 xs=sorted({x for r in rectangles for x in (r[0],r[2])});total=0
 for left,right in zip(xs,xs[1:]):
  intervals=sorted((r[1],r[3]) for r in rectangles if r[0]<right and r[2]>left)
  end=None;length=0
  for low,high in intervals:
   if end is None or low>end:length+=high-low;end=high
   elif high>end:length+=high-end;end=high
  total+=(right-left)*length
 return total

def native_evidence(textpage,width,height,rotation=0,origin=(0,0)):
 """PDFium positions are bottom-left; return original top-left PDF points."""
 good=[];damaged=[];chars=[]
 def flush():
  if not chars:return
  value=''.join(c for c,_ in chars);boxes=[b for _,b in chars];box=(min(b[0] for b in boxes),min(b[1] for b in boxes),max(b[2] for b in boxes),max(b[3] for b in boxes));chars.clear()
  if not area(box):return
  points=[[box[0],box[1]],[box[2],box[1]],[box[2],box[3]],[box[0],box[3]]]
  item={'text':value,'confidence':1.0,'box_points':points,'box':points,'x':(box[0]+box[2])/2/width,'y':(box[1]+box[3])/2/height,'source':'native'}
  (damaged if BAD.search(value) else good).append(item)
 for index in range(textpage.count_chars()):
  c=textpage.get_text_range(index,1)
  if not c or c.isspace():flush();continue
  try:l,b,r,t=textpage.get_charbox(index)
  except Exception:flush();continue
  l-=origin[0];r-=origin[0];b-=origin[1];t-=origin[1]
  def point(x,y):
   if rotation==90:return y,x
   if rotation==180:return width-x,y
   if rotation==270:return width-y,height-x
   return x,height-y
  corners=[point(x,y) for x,y in ((l,b),(r,b),(r,t),(l,t))]
  chars.append((c,(min(x for x,y in corners),min(y for x,y in corners),max(x for x,y in corners),max(y for x,y in corners))))
 flush();return good,damaged

def gap_regions(detections,native,damaged,page_bounds,padding=2.0):
 """Retain detected text absent from readable native evidence, never guess words."""
 result=[]
 padded_native=[]
 for item in native:
  l,t,r,b=bounds(item);margin=max(2.0,(b-t)*.5)
  padded_native.append({'box_points':[[l-margin,t-margin],[r+margin,b+margin]]})
 for detection in detections:
  box=bounds(detection);size=area(box)
  if size<=0:continue
  covered=covered_area(box,padded_native)
  bad=any(overlap(box,bounds(item))>0 for item in damaged)
  if covered/size>=.65 and not bad:continue
  padded=[max(page_bounds[0],box[0]-padding),max(page_bounds[1],box[1]-padding),min(page_bounds[2],box[2]+padding),min(page_bounds[3],box[3]+padding)]
  if not any(overlap(padded,prior)/max(1,min(area(padded),area(prior)))>.9 for prior in result):result.append(padded)
 return result

def merge_items(native,recovered):
 result=list(native)
 for item in recovered:
  box=bounds(item);same=[p for p in result if p['text'].strip()==item['text'].strip() and overlap(box,bounds(p))/max(.01,min(area(box),area(bounds(p))))>.65]
  if not same:result.append(item)
 return result
