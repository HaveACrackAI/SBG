"""Map rotated crop pixels back to their original source-pixel frame."""
def unrotate_point(x,y,angle,width,height):
    if angle==90:return width-y,x
    if angle==180:return width-x,height-y
    if angle==270:return y,height-x
    if angle!=0:raise ValueError('OCR rotation must be a quarter turn.')
    return x,y
