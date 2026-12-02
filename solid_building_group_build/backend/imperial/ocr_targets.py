"""Bounded title recovery for sheets whose ordinary title passes failed."""
import hashlib

def document_fingerprint(pdf):
    return hashlib.sha256((str(pdf.resolve())+str(pdf.stat().st_size)+str(pdf.stat().st_mtime_ns)+'reader-v4').encode()).hexdigest()

def sideways_title_jobs(document, sizes, page_numbers, image_dir):
    jobs=[]
    for number in page_numbers:
        page=document[number-1];w,h=sizes[number-1]
        image=page.render(scale=120/72).to_pil()
        for side,(left,right) in enumerate(((0,.25),(.75,1))):
            path=image_dir/f'title-{number}-side-{side}.png'
            image.crop((round(left*image.width),0,round(right*image.width),image.height)).save(path)
            for angle in (90,270):
                jobs.append({'page':number,'path':str(path),'bounds':[left*w,0,right*w,h],
                             'sheet_size':[w,h],'stage':'title-sideways','rotation_degrees':angle})
        page.close()
    return jobs
