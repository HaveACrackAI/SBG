# frozen_string_literal: true
module SolidBuildingGroupBuild
  module ArchitecturalDimensions
    extend self
  def dimension(d,p,v,a,b,axis,line,kind,building_edge=nil)
    pa=v.model_to_paper_point(a[0]);pb=v.model_to_paper_point(b[0])
    return if (axis==:x ? pa.x-pb.x : pa.y-pb.y).abs<0.4/25.4
    alignment=axis==:x ? Layout::LinearDimension::DIMENSION_LINE_HORIZONTAL : Layout::LinearDimension::DIMENSION_LINE_VERTICAL
    dim=Layout::LinearDimension.new(pa,pb,8/25.4,alignment)
    dimension_layer=d.layers.find{|layer|layer.name=='SBG Dimensions and Levels'} || d.layers.first
    d.add_entity(dim,dimension_layer,p)
    dim.connect(Layout::ConnectionPoint.new(v,a[0],a[1].to_s),Layout::ConnectionPoint.new(v,b[0],b[1].to_s))
    dim.auto_scale=true
    dim.start_extent_point=axis==:x ? Geom::Point2d.new(pa.x,line) : Geom::Point2d.new(line,pa.y)
    dim.end_extent_point=axis==:x ? Geom::Point2d.new(pb.x,line) : Geom::Point2d.new(line,pb.y)
    # Start extension lines just outside the building envelope. Connection
    # points may be inner frame or partition faces; a fixed tiny offset lets
    # those extension lines run through the rooms.
    if building_edge
      start_normal=axis==:x ? pa.y : pa.x
      end_normal=axis==:x ? pb.y : pb.x
      # Leave only a 2.5 mm paper tick beneath each dimension line. The
      # witness line never runs back to the building, regardless of which
      # stacked chain it belongs to.
      chain_gap=(line-building_edge).abs
      outside_clearance=[chain_gap-2.5/25.4,0].max
      dim.start_offset_length=(start_normal-building_edge).abs+outside_clearance
      dim.end_offset_length=(end_normal-building_edge).abs+outside_clearance
    else
      dim.start_offset_length=1.5/25.4;dim.end_offset_length=1.5/25.4
    end
    span=(axis==:x ? pa.x-pb.x : pa.y-pb.y).abs*25.4
    # A 150/160 result is a finish or brick-leaf fragment, not an approved
    # construction set-out. External walls are dimensioned as the complete
    # brick-and-cavity build-up, with the frame thickness shown separately.
    return d.remove_entity(dim) && nil if span>=1.20 && span<=2.00 && kind.match?(/wall|return|frame|construction/i)
    if span<8
      caption=dim.text
      # Pull short wall values perpendicular to their own chain. This places
      # 90 mm frame labels into the clear space between the third and fourth
      # chains instead of over the adjoining room-span number.
      outward=building_edge && line<building_edge ? -1 : 1
      lift=span<=1.1 ? 4.0 : 2.0
      delta=axis==:x ? Geom::Vector2d.new(0,outward*lift/25.4) : Geom::Vector2d.new(outward*lift/25.4,0)
      caption.transform!(Geom::Transformation2d.translation(delta))
      dim.text=caption
      dim.leader_line_type=Layout::LinearDimension::LEADER_LINE_TYPE_TWO_SEGMENT
    else
      # Essential Designs-style readable offset: text sits just clear of the
      # dimension line instead of being printed directly over it.
      caption=dim.text
      outward=building_edge && line<building_edge ? -1 : 1
      delta=axis==:x ? Geom::Vector2d.new(0,outward*1.5/25.4) : Geom::Vector2d.new(outward*1.5/25.4,0)
      caption.transform!(Geom::Transformation2d.translation(delta))
      dim.text=caption
    end
    # Apply visual styling last. Assigning transformed text resets a native
    # dimension's style, so earlier styling silently reverted to LayOut's
    # heavy black defaults on save.
    dim.style=SolidBuildingGroupBuild::AnnotationStandard.dimension_style
    dim.set_attribute('SBG','dimension_basis',kind)
    dim
  end

    def build(document, page, viewport, model, level)
      walls = model.entities.grep(Sketchup::Group).select { |g| g.get_attribute('solid_building_group_build', 'external_envelope_level_id') == level && g.get_attribute('solid_building_group_build','kind')=='wall' && g.get_attribute('solid_building_group_build','centreline_mm') && Generators.wall_parameters(g)['classification']=='external' }
      raise "No external wall perimeter for #{level}" if walls.empty?
      roles = [:outer, :frame_outer, :frame_inner]
      paths = roles.to_h { |role| [role, walls.flat_map { |g| SegmentWalls.path(g, role).map { |q| [q, g.persistent_id] } }] }
      outer = paths[:outer]
      paper = outer.map { |r| viewport.model_to_paper_point(r[0]) }
      minx, maxx = paper.map(&:x).minmax
      miny, maxy = paper.map(&:y).minmax
      cx = (minx + maxx) / 2; cy = (miny + maxy) / 2
      openings = model.entities.grep(Sketchup::Group).filter_map do |g|
        next unless g.get_attribute('solid_building_group_build', 'level_id') == level
        next unless g.get_attribute('solid_building_group_build','window_spec_json') || g.get_attribute('solid_building_group_build','door_spec_json')
        host_pid=g.get_attribute('solid_building_group_build','host_wall_pid');host=walls.find{|wall|wall.persistent_id==host_pid.to_i};next unless host
        frame = g.entities.grep(Sketchup::Group).find { |c| c.name.match?(/Window frame|Door jamb|Door frame/i) }
        next unless frame
        b=frame.bounds; a=b.center.clone; z=b.center.clone
        if b.width > b.height; a.x=b.min.x;z.x=b.max.x;else;a.y=b.min.y;z.y=b.max.y;end
        [[a.transform(g.transformation),g.persistent_id],[z.transform(g.transformation),g.persistent_id]]
      end.flatten(1)
      count = 0
      [:top,:bottom,:left,:right].each do |side|
        horizontal=[:top,:bottom].include?(side)
        selection=lambda do |items|
          items.select do |r|
            p=viewport.model_to_paper_point(r[0])
            case side; when :top; p.y<=cy;when :bottom;p.y>=cy;when :left;p.x<=cx;else;p.x>=cx;end
          end
        end
        outside=selection.call(outer)
        sets=[selection.call(paths[:frame_outer]+paths[:frame_inner])+selection.call(openings), selection.call(paths[:frame_outer]), outside, outside]
        edge={top:miny,bottom:maxy,left:minx,right:maxx}[side]
        sign=[:top,:left].include?(side) ? -1 : 1
        sets.each_with_index do |set,tier|
          sorted=set.sort_by { |r| p=viewport.model_to_paper_point(r[0]);horizontal ? p.x : p.y }.uniq { |r| p=viewport.model_to_paper_point(r[0]); ((horizontal ? p.x : p.y)*25.4*100).round }
          sorted=[sorted.first,sorted.last].compact if tier==3
          sorted.each_cons(2) do |a,b|
            kind=['Opening and framing set-out','Frame returns','Complete external wall returns','Overall external extent'][tier]
            dim=dimension(document,page,viewport,a,b,horizontal ? :x : :y,edge+sign*(12+tier*9)/25.4,kind,edge)
            count+=1 if dim
          end
        end
      end
      count + room_dimensions(document,page,viewport,model,level)
    end

    def room_dimensions(document,page,viewport,model,level)
      walls=model.entities.grep(Sketchup::Group).select{|g|g.get_attribute(ArchitecturalGenerator::D,'kind')=='wall' && g.get_attribute(ArchitecturalGenerator::D,'centreline_mm') && g.get_attribute(ArchitecturalGenerator::D,'external_envelope_level_id')==level}
      segments=walls.flat_map do |wall|
        external=Generators.wall_parameters(wall)['classification']=='external'
        (external ? [:inner] : [:inner,:outer]).flat_map{|role|SegmentWalls.path(wall,role).each_cons(2).map{|a,b|[a,b,wall.persistent_id]}}
      end
      count=0
      ArchitecturalGenerator.records(model,'zone_spec_json').each do |_,zone|
        next unless zone['level_id']==level
        points=zone['outline_mm'] || [];next if points.length<3
        q=Geom::Point3d.new((points.sum{|p|p[0]}/points.length).mm,(points.sum{|p|p[1]}/points.length).mm,zone['level_rl_mm'].to_f.mm)
        polygon=points.map{|p|Geom::Point3d.new(p[0].mm,p[1].mm,q.z)}
        next unless Geom.point_in_polygon_2D(q,polygon,true)
        [:x,:y].each do |axis|
          other=axis==:x ? :y : :x
          hits=segments.filter_map do |a,b,pid|
            delta=b.send(other)-a.send(other);next if delta.abs<0.01.mm
            fraction=(q.send(other)-a.send(other))/delta;next unless fraction.between?(0,1)
            point=q.clone;point.send("#{axis}=",a.send(axis)+(b.send(axis)-a.send(axis))*fraction);[point,pid]
          end
          a=hits.select{|r|r[0].send(axis)<q.send(axis)-1.mm}.max_by{|r|r[0].send(axis)}
          b=hits.select{|r|r[0].send(axis)>q.send(axis)+1.mm}.min_by{|r|r[0].send(axis)}
          next unless a && b
          length=(b[0].send(axis)-a[0].send(axis)).to_mm;next unless length.between?(500,15000)
          pp=viewport.model_to_paper_point(q);dim=dimension(document,page,viewport,a,b,axis,(axis==:x ? pp.y : pp.x)+4/25.4,'Finished-face room cross-section')
          next unless dim
          dim.set_attribute('SBG','room_dimension',zone['id']);dim.set_attribute('SBG','room_name',zone['name']);count+=1
        end
      end
      count
    end
  end
end
