# frozen_string_literal: true
module SolidBuildingGroupBuild
  module GutterRun
    extend self
    D='solid_building_group_build'
    # NSW Hi-Front dimensions: 138 overall, 89 front, 57 back, 90 base.
    # Curve facets and 1mm display shell are presentation allowances.
    SECTION=[[0,-32],[0,-89],[90,-89],[113,-82],[130,-67],[138,-45],[138,0],[126,0],[126,-1],[137,-1],[137,-45],[129,-66],[112,-81],[90,-88],[1,-88],[1,-32]].freeze
    OUTLINE=SECTION.first(8).freeze
    def build(m,parent,coordinates,material,side:1)
      points=coordinates.map{|p|Geom::Point3d.new(p.map(&:mm))}
      raise 'Gutter needs at least two points' if points.size<2
      closed=points.first.distance(points.last).to_mm<0.01
      raise 'Gutter run must be level in this prototype' if points.any?{|p|(p.z-points.first.z).to_mm.abs>0.01}
      dirs=points.each_cons(2).map{|a,b|v=b-a;raise 'Duplicate gutter vertex' if v.length.to_mm<1;v.normalize}
      normals=dirs.map{|v|Geom::Vector3d.new(-v.y,v.x,0).normalize}
      vertex=lambda do |i,offset,height|
        point=points[i];ids=[];ids<<((i-1)%dirs.size) if closed || i>0;ids<<(i%dirs.size) if closed || i<dirs.size
        lines=ids.map{|j|[point.offset(normals[j],side*offset.mm),dirs[j]]}
        result=if lines.size==1 then lines.first.first else
          Geom.intersect_line_line(*lines) || (lines.first.first.distance(lines.last.first).to_mm<0.01 && dirs[ids.first].dot(dirs[ids.last])>0 ? lines.first.first : nil)
        end
        raise 'Unsupported gutter return' unless result
        raise 'Gutter miter too long' if result.distance(point).to_mm>1000
        result.offset(Z_AXIS,height.mm)
      end
      profiles=points.each_index.map{|i|SECTION.map{|u,v|vertex.call(i,u,v)}}
      root=parent.entities.add_group;root.name='SBG Quad 115 Slotted Hi-Front gutter';root.layer=m.layers['SB_ROOF_GUTTERS'] || m.layers.add('SB_ROOF_GUTTERS')
      shell=root.entities.add_group;shell.name='Continuous gutter with mitred returns';shell.layer=root.layer
      profiles.each_cons(2){|a,b|SECTION.size.times{|j|k=(j+1)%SECTION.size;shell.entities.add_face(a[j],a[k],b[k],b[j])}}
      unless closed
        shell.entities.add_face(profiles.first);shell.entities.add_face(profiles.last)
        [0,points.size-1].each do |i|
          cap=root.entities.add_group;cap.name=i==0 ? 'Gutter stop end — start' : 'Gutter stop end — finish'
          cap.layer=m.layers['SB_ROOF_GUTTER_STOP_ENDS'] || m.layers.add('SB_ROOF_GUTTER_STOP_ENDS')
          face=cap.entities.add_face(OUTLINE.map{|u,v|vertex.call(i,u,v)})
          inward=i==0 ? dirs.first : dirs.last.reverse
          face.reverse! if face.normal.dot(inward)<0;face.pushpull(1.mm)
          cap.entities.grep(Sketchup::Face).each{|f|f.material=material;f.back_material=material}
          raise 'Invalid stop end' unless cap.manifold?
          cap.set_attribute(D,'role','gutter_stop_end')
        end
      end
      slot_count=0
      points.each_cons(2).with_index do |(a,b),i|
        distance=a.distance(b).to_mm;at=150.0
        direction=dirs[i]
        front_limits=[profiles[i][6],profiles[i+1][6]].map{|p|(p-a).dot(direction).to_mm}.minmax
        while at+50<distance-100
          # A return can shorten the front face beyond the path's end clearance.
          if at<front_limits.first+1 || at+50>front_limits.last-1
            at+=200
            next
          end
          normal=normals[i];direction=dirs[i]
          pts=[[at,-25],[at+50,-25],[at+50,-19],[at,-19]].map{|along,z|a.offset(direction,along.mm).offset(normal,side*138.mm).offset(Z_AXIS,z.mm)}
          face=shell.entities.add_face(pts);raise 'Gutter slot failed' unless face
          face.reverse! if face.normal.dot(normal)*side<0
          face.pushpull(-1.mm);slot_count+=1;at+=200
        end
      end
      shell.entities.grep(Sketchup::Face).each{|f|f.material=material;f.back_material=material}
      raise 'Invalid gutter shell' unless shell.manifold?
      root.set_attribute(D,'path_mm',coordinates.to_json)
      root.set_attribute(D,'stop_end_count',closed ? 0 : 2)
      root.set_attribute(D,'miter_count',closed ? dirs.size : dirs.size-1)
      root.set_attribute(D,'profile','Quad 115 Slotted Hi-Front (NSW)')
      root.set_attribute(D,'slot_count',slot_count)
      root.set_attribute(D,'profile_source','https://www.stramit.com.au/products/rainwater-solutions/quad-gutters/')
      root.set_attribute(D,'scope','Published overall dimensions; curves and 50x6 slots at 200 centres are presentation allowances, not fabrication or hydraulic design. Falls, outlets and brackets pending.')
      root
    end
  end
end
