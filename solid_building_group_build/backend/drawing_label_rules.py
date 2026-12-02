"""Shared interpretation of positioned room labels and explicitly headed metric rows."""
import re

ROOM_NAMES={'LOUNGE','KITCHEN','DINING','FAMILY','BATH','BATHROOM','ENSUITE','WIR','WC','GARAGE','VOID',"L'DRY",'LAUNDRY','ENTRY','STUDY','RUMPUS','ROBE','LINEN','PANTRY','HALL','STORE','STORAGE'}


def room_label(words,index):
    word=words[index];token=word['text'].upper().strip(' ,;:()');members=[word]
    if not word.get('upright',True) and token not in ROOM_NAMES and token[::-1] in ROOM_NAMES:
        token=token[::-1]
    compact=re.fullmatch(r'(?:BEDROOM|BED)\s*(\d+)',token)
    if compact:return 'Bed '+compact[1],members
    def following(pattern,gap):
        return [other for other in words if re.fullmatch(pattern,other['text'],re.I)
                and abs(float(other['top'])-float(word['top']))<=5
                and 0<=float(other['x0'])-float(word['x1'])<=gap]
    if token in {'BED','BEDROOM'}:
        nearby=following(r'\d+',24)
        if not nearby:return None,members
        number=min(nearby,key=lambda other:float(other['x0']))
        return 'Bed '+number['text'],members+[number]
    if token in {'HOME','RUMPUS'}:
        nearby=following('OFFICE' if token=='HOME' else 'ROOM',35)
        if nearby:
            other=min(nearby,key=lambda other:float(other['x0']))
            return ('Home Office' if token=='HOME' else 'Rumpus Room'),members+[other]
    if token in ROOM_NAMES:
        return ('Laundry' if token in {"L'DRY",'LAUNDRY'} else token.title()),members
    return None,members


def numbered_metric_rows(sections,kind):
    records={};pages=set();prefix='W' if kind=='Window' else 'D'
    for page,text in sections:
        header=re.search(r'\bMARK\s+(WIDTH|HEIGHT)\s+(WIDTH|HEIGHT)\s+(MODEL|DESCRIPTION)\b',text,re.I)
        if not header or header[1].upper()==header[2].upper():continue
        page_rows=[]
        for line in text[header.end():].splitlines():
            match=re.match(r'^\s*'+prefix+r'?(\d{1,3})\s+(\d{3,5})\s+(\d{3,5})\s+([A-Za-z0-9][A-Za-z0-9 ._/-]*)',line)
            if not match:continue
            mark,a,b,detail=match.groups();dims={header[1].lower():int(a),header[2].lower():int(b)}
            if kind=='Window':
                model=detail.split()[0].upper()
                if not re.match(r'[A-Z]',model):continue
                row=dict(name=prefix+str(int(mark)),level=None,room=None,operation='Schedule model',model=model,
                         count=1,opening_height_mm=dims['height'],opening_width_mm=dims['width'],head_height_mm=None,
                         frame=None,glazing=None,source_pages=[page],review_state='head_height_required')
            else:
                row=dict(mark=prefix+str(int(mark)),opening_height_mm=dims['height'],opening_width_mm=dims['width'],
                         description=detail.strip(),source_pages=[page],review_state='unreviewed')
            page_rows.append(row)
        if not page_rows:continue
        pages.add(page)
        for row in page_rows:
            key=row.get('name') or row['mark']
            if key not in records:records[key]=row
            elif records[key] is not None:
                previous=records[key]
                if any(previous[k]!=row[k] for k in ['opening_height_mm','opening_width_mm']):records[key]=None
                else:previous['source_pages']=sorted(set(previous['source_pages']+row['source_pages']))
    return [row for row in records.values() if row is not None],pages
