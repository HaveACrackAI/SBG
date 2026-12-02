# frozen_string_literal: true
module SolidBuildingGroupBuild
  # Horizontal clear-space sections for added floor layers. Uses actual member
  # faces, including concave boundaries; never substitutes bounding rectangles.
  module LayerSections
    extend self
    def leaves(groups, transform=Geom::Transformation.new, &block)
      groups.each do |group|
        t=transform*group.transformation
        yield(group,t) unless group.entities.grep(Sketchup::Face).empty?
        leaves(group.entities.grep(Sketchup::Group),t,&block)
      end
    end
    def intervals(groups,low,high,transform=Geom::Transformation.new)
      heights=[low,high]
      leaves(groups,transform) do |group,t|
        group.entities.grep(Sketchup::Edge).each do |edge|
          edge.vertices.each do |vertex|
            z=vertex.position.transform(t).z.to_mm
            heights<<z if z>low+0.001 && z<high-0.001
          end
        end
      end
      heights.sort.uniq.each_cons(2).select{|a,b|b-a>0.001}
    end
    def at(groups,z,transform=Geom::Transformation.new)
      parts=[]
      leaves(groups,transform) do |group,t|
        segments=[]
        group.entities.grep(Sketchup::Face).each do |face|
          points=face.edges.filter_map do |edge|
            a,b=edge.vertices.map{|v|v.position.transform(t).to_a.map(&:to_mm)}
            next unless (a[2]<z && b[2]>z)||(b[2]<z && a[2]>z)
            ratio=(z-a[2])/(b[2]-a[2])
            [a[0]+ratio*(b[0]-a[0]),a[1]+ratio*(b[1]-a[1])]
          end
          next if points.size<2
          axis=(points.map(&:first).max-points.map(&:first).min)>(points.map(&:last).max-points.map(&:last).min) ? 0 : 1
          points.sort_by{|point|point[axis]}.each_slice(2){|pair|segments<<pair if pair.size==2}
        end
        unless group.manifold?
          parts.concat(polygon_sections(group,t,segments,z))
          next
        end
        loops=[]
        until segments.empty?
          a,b=segments.shift;loop_points=[a,b]
          until distance(loop_points.first,loop_points.last)<0.001
            index=segments.index{|pair|pair.any?{|point|distance(point,loop_points.last)<0.001}}
            raise ArgumentError,"Open assembly section in #{group.name} at #{z.round(3)}mm (#{segments.size} remaining)." unless index
            pair=segments.delete_at(index)
            loop_points<<pair.find{|point|distance(point,loop_points.last)>=0.001}
          end
          loop_points.pop
          loops<<FloorOutline.validate(loop_points) if loop_points.size>=3
        end
        loops.sort_by!{|polygon|-FloorOutline.area(polygon).abs}
        filled=[]
        loops.each do |polygon|
          depth=loops.count{|other|other!=polygon && FloorOutline.area(other).abs>FloorOutline.area(polygon).abs && FloorOutline.contains?(other,polygon.first)}
          triangles=FloorOutline.triangles(polygon)
          filled=depth.odd? ? FloorOutline.subtract(filled,triangles) : filled+triangles
        end
        parts.concat(filled)
      end
      parts
    end
    # Native wall framing contains touching studs/plates in one group rather
    # than separate manifold members. Polygonise its actual section linework,
    # then test each cell against its faces instead of assuming closed loops.
    def polygon_sections(group,transform,segments,z)
      temp=Sketchup.active_model.entities.add_group
      edges=segments.map{|a,b|temp.entities.add_line([a[0].mm,a[1].mm,0],[b[0].mm,b[1].mm,0])}.compact
      edges.each{|edge|edge.find_faces if edge.valid?}
      inverse=transform.inverse
      direction=Geom::Vector3d.new(0,0,1).transform(inverse)
      result=[]
      temp.entities.grep(Sketchup::Face).each do |cell|
        mesh=cell.mesh(0)
        triangles=mesh.polygons.map{|polygon|polygon.map{|i|mesh.point_at(i.abs)}}
        sample=triangles.first
        next unless sample && sample.size>=3
        x=sample.sum{|point|point.x.to_mm}/sample.size;y=sample.sum{|point|point.y.to_mm}/sample.size
        point=Geom::Point3d.new(x.mm,y.mm,z.mm).transform(inverse)
        hits=group.entities.grep(Sketchup::Face).filter_map do |face|
          hit=Geom.intersect_line_plane([point,direction],face.plane)
          next unless hit && [Sketchup::Face::PointInside,Sketchup::Face::PointOnEdge,Sketchup::Face::PointOnVertex].include?(face.classify_point(hit))
          hit.transform(transform).z.to_mm.round(4)
        end.uniq.sort
        next unless hits.size>=2 && hits.count{|height|height<z}.odd? && z<hits.last
        triangles.each{|triangle|result<<triangle.map{|vertex|[vertex.x.to_mm,vertex.y.to_mm]}}
      end
      result
    ensure
      temp.erase! if temp && temp.valid?
    end

    def distance(a,b)
      Math.hypot(a[0]-b[0],a[1]-b[1])
    end
  end
end
