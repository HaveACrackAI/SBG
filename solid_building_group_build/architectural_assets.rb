# frozen_string_literal: true
module SolidBuildingGroupBuild
 module ArchitecturalAssets
 extend self
 INK=Sketchup::Color.new(35,35,35)
 GOLD=Sketchup::Color.new(182,153,78)
  # Reference-sheet coordinates are authored on the reviewed A2 frame.
  PAPER_FACTOR = 420.0 / 594.0
  def mm(n); n.to_f * PAPER_FACTOR / 25.4; end
  def reference_mm(inches); inches * 25.4 / PAPER_FACTOR; end
  def pt(x,y); Geom::Point2d.new(mm(x),mm(y)); end
  def box(x,y,w,h); Geom::Bounds2d.new(mm(x),mm(y),mm(w),mm(h)); end
  def text(s,x,y,w=100,h=10,size=9,bold=false,color=INK)
    e = Layout::FormattedText.new(s,box(x,y,w,h))
    st = Layout::Style.new
    st.font_family='Arial'; st.font_size=size * PAPER_FACTOR; st.text_bold=bold
    st.text_color=color; st.text_alignment=Layout::Style::ALIGN_LEFT
    e.style=st; e
  end
  def line(x,y,x2,y2,width=0.5,color=INK,dash=false)
    e=Layout::Path.new(pt(x,y),pt(x2,y2))
    st=Layout::Style.new; st.stroked=true; st.stroke_width=width
    st.stroke_color=color; st.solid_filled=false
    st.stroke_pattern=Layout::Style::STROKE_PATTERN_DASH if dash
    e.style=st; e
  end
  def rect(x,y,w,h,fill=nil,width=0.5)
    e=Layout::Rectangle.new(box(x,y,w,h)); st=Layout::Style.new
    st.stroked=true; st.stroke_width=width; st.stroke_color=INK
    st.solid_filled=!fill.nil?; st.fill_color=fill if fill
    e.style=st; e
  end
  def circle(x,y,d)
    e=Layout::Ellipse.new(box(x,y,d,d)); st=Layout::Style.new
    st.stroked=true; st.stroke_width=0.6; st.stroke_color=INK
    st.solid_filled=true; st.fill_color=Sketchup::Color.new('white'); e.style=st; e
  end
  def smoke_alarm_legend(x,y)
    red=Sketchup::Color.new(210,35,35)
    d=5.0;cx=x+d/2;cy=y+d/2
    ring=Layout::Ellipse.new(box(x,y,d,d));rs=Layout::Style.new
    rs.stroked=true;rs.stroke_width=0.6;rs.stroke_color=red;rs.solid_filled=false;ring.style=rs
    sa=text('SA',x-0.05,y+0.95,d+0.1,3.0,4.8,true,red);ss=sa.style;ss.text_alignment=Layout::Style::ALIGN_CENTER;sa.style=ss
    # Four restrained registration strokes like the reference mark - not a
    # radial sunburst.
    marks=[line(cx-1.0,y-0.7,cx+1.0,y-0.7,0.35,red),line(cx-1.0,y+d+0.7,cx+1.0,y+d+0.7,0.35,red),
      line(x-0.7,cy-1.0,x-0.7,cy+1.0,0.35,red),line(x+d+0.7,cy-1.0,x+d+0.7,cy+1.0,0.35,red)]
    [ring,sa,*marks,
      text('INDICATES SMOKE ALARM',x+9,y-0.4,90,4.5,7.5,true),
      text('PERMANENTLY WIRED TO MAINS',x+9,y+4.1,115,4.5,7.5,true)]
  end
 end
end
