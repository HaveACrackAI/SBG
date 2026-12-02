# frozen_string_literal: true
module SolidBuildingGroupBuild
  module Generators
    # Sorted clear spans after subtracting any number of opening intervals.
    def remaining_spans(length, cuts)
      cursor=0.0; spans=[]
      cuts.sort_by(&:first).each do |a,b|
        a=[[a,0].max,length].min;b=[[b,0].max,length].min
        spans<<[cursor,a] if a>cursor+0.001.mm
        cursor=[cursor,b].max
      end
      spans<<[cursor,length] if cursor<length-0.001.mm
      spans
    end

    def multi_cut_face(entities,a,b,cuts,bottom,height,material)
      floor,holes=cuts.partition{|cut|cut[2]<=bottom+0.001.mm}
      polygon=[a.offset(Z_AXIS,bottom)]
      floor.each{|l,r,_,top|polygon.concat([l.offset(Z_AXIS,bottom),l.offset(Z_AXIS,top),r.offset(Z_AXIS,top),r.offset(Z_AXIS,bottom)])}
      polygon.concat([b.offset(Z_AXIS,bottom),b.offset(Z_AXIS,height),a.offset(Z_AXIS,height)])
      # A cavity pocket may continue exactly from a joined wall endpoint.
      # Remove only consecutive duplicate vertices at that boundary; the
      # opening itself and the finished wall face remain unchanged.
      polygon=polygon.each_with_object([]){|point,clean|clean<<point if clean.empty? || clean.last.distance(point)>0.001.mm}
      face_with_material(entities,polygon,material)
      holes.each do |l,r,sill,top|
        points=[l.offset(Z_AXIS,sill),r.offset(Z_AXIS,sill),r.offset(Z_AXIS,top),l.offset(Z_AXIS,top)]
        edges=4.times.map{|i|entities.add_line(points[i],points[(i+1)%4])}
        edges.each(&:find_faces)
        area=l.distance(r)*(top-sill)
        face=edges.flat_map(&:faces).uniq.find{|f|(f.area-area).abs<0.01}
        raise ArgumentError,'Could not form an opening in the wall face.' unless face
        entities.erase_entities(face)
      end
    end

    def add_multi_opening_solid(entities,a,b,c,d,openings,height,material,anchor_a,anchor_b,bottom=0)
      direction=(anchor_b-anchor_a).normalize
      normal=Geom::Vector3d.new(-direction.y,direction.x,0)
      normal.reverse! if normal.dot(c-a)<0
      outer=[];inner=[]
      openings.sort_by{|o|o['offset_mm'].to_f}.each do |o|
        start=anchor_a.offset(direction,o['offset_mm'].to_f.mm)
        finish=start.offset(direction,o['width_mm'].to_f.mm)
        sill=o['sill_mm'].to_f.mm;top=sill+o['height_mm'].to_f.mm
        outer<<[start.offset(normal,(a-anchor_a).dot(normal)),finish.offset(normal,(a-anchor_a).dot(normal)),sill,top]
        inner<<[start.offset(normal,(c-anchor_a).dot(normal)),finish.offset(normal,(c-anchor_a).dot(normal)),sill,top]
      end
      multi_cut_face(entities,a,b,outer,bottom,height,material)
      multi_cut_face(entities,c,d,inner,bottom,height,material)
      [[a,c],[b,d]].each{|p,q|face_with_material(entities,[p.offset(Z_AXIS,bottom),q.offset(Z_AXIS,bottom),q.offset(Z_AXIS,height),p.offset(Z_AXIS,height)],material)}
      face_with_material(entities,[a,b,d,c].map{|p|p.offset(Z_AXIS,height)},material)
      previous_a=a;previous_c=c
      outer.zip(inner).each do |out,ins|
        l,r,sill,top=out;il,ir=ins
        [[l,il],[r,ir]].each{|p,q|face_with_material(entities,[p.offset(Z_AXIS,sill),q.offset(Z_AXIS,sill),q.offset(Z_AXIS,top),p.offset(Z_AXIS,top)],material)}
        face_with_material(entities,[l,r,ir,il].map{|p|p.offset(Z_AXIS,top)},material)
        if sill>bottom+0.001.mm
          face_with_material(entities,[l,r,ir,il].map{|p|p.offset(Z_AXIS,sill)},material)
        else
          face_with_material(entities,[previous_a,l,il,previous_c].map{|p|p.offset(Z_AXIS,bottom)},material) if previous_a.distance(l)>0.001.mm
          previous_a=r;previous_c=ir
        end
      end
      face_with_material(entities,[previous_a,b,d,previous_c].map{|p|p.offset(Z_AXIS,bottom)},material) if previous_a.distance(b)>0.001.mm
    end

    def multi_opening_membrane(entities,a,b,openings,height,material)
      direction=(b-a).normalize
      cuts=openings.sort_by{|o|o['offset_mm'].to_f}.map do |o|
        l=a.offset(direction,o['offset_mm'].to_f.mm)
        [l,l.offset(direction,o['width_mm'].to_f.mm),o['sill_mm'].to_f.mm,(o['sill_mm'].to_f+o['height_mm'].to_f).mm]
      end
      multi_cut_face(entities,a,b,cuts,0,height,material)
    end
  end
end
