# frozen_string_literal: true
require 'json'

module SolidBuildingGroupBuild
  # Roof ownership is explicit. Geometry is generated only after the preview.
  module SkillionWallInfills
    extend self
    D = 'solid_building_group_build'
    EPS = 0.001

    def inside?(point, polygon)
      x,y=point; hit=false
      polygon.each_with_index do |a,i|
        b=polygon[(i+1)%polygon.length]
        dx=b[0]-a[0];dy=b[1]-a[1]
        cross=(x-a[0])*dy-(y-a[1])*dx
        return true if cross.abs<=EPS*Math.hypot(dx,dy) && x.between?([a[0],b[0]].min-EPS,[a[0],b[0]].max+EPS) && y.between?([a[1],b[1]].min-EPS,[a[1],b[1]].max+EPS)
        hit=!hit if (a[1]>y)!=(b[1]>y) && x<(b[0]-a[0])*(y-a[1])/(b[1]-a[1]).to_f+a[0]
      end
      hit
    end

    def intervals(a,b,polygon)
      dx=b[0]-a[0];dy=b[1]-a[1]; cuts=[0.0,1.0]
      polygon.each_with_index do |c,i|
        e=polygon[(i+1)%polygon.length];ex=e[0]-c[0];ey=e[1]-c[1]
        den=dx*ey-dy*ex
        next if den.abs<EPS
        cx=c[0]-a[0];cy=c[1]-a[1]
        t=(cx*ey-cy*ex)/den.to_f;u=(cx*dy-cy*dx)/den.to_f
        cuts<<[[t,0.0].max,1.0].min if t.between?(-EPS,1+EPS) && u.between?(-EPS,1+EPS)
      end
      cuts.sort.uniq.each_cons(2).select do |lo,hi|
        t=(lo+hi)/2
        hi-lo>1e-7 && inside?([a[0]+dx*t,a[1]+dy*t],polygon)
      end
    end

    def roof_data(roof)
      raise 'Select an SBG skillion roof.' unless roof.get_attribute(D,'kind')=='skillion_roof'
      p=JSON.parse(roof.get_attribute(D,'gable_parameters_json','{}'))
      raise 'Trussed roof infill bearing needs a separate detail; use cut-on-site skillions for this test.' if p['construction']=='Trussed'
      unless p['roof_outline_mm'] && p['slope_axis']
        raise 'This roof has no usable footprint.' unless p['footprint'] && p['skillion_direction']
        length,span,_=SkillionRoof.layout(p)
        outline=[[0,0],[length,0],[length,span],[0,span]]
        p=p.merge('roof_outline_mm'=>outline,'traced_wall_outline_mm'=>outline,'slope_axis'=>1,'slope_sign'=>1,'infill_underside_reference_z_mm'=>p.fetch('bearing_level')+30+90*Math.tan(p.fetch('pitch').to_f*Math::PI/180))
      end
      p
    end

    def underside(roof,p,world)
      local=world.transform(roof.transformation.inverse)
      xy=[local.x.to_mm,local.y.to_mm]
      slope=Math.tan(p.fetch('pitch').to_f*Math::PI/180)*p.fetch('slope_sign')
      if p['infill_underside_reference_z_mm']
        z=p['infill_underside_reference_z_mm']+slope*xy[1]
      else
        depth=p.fetch('rafter_depth').to_f+p.fetch('skin',5).to_f+p.fetch('blanket_installed_mm',10).to_f+p.fetch('batten_depth',35).to_f
        z=p.fetch('roof_reference_z_mm')+slope*(xy[p.fetch('slope_axis')]-p.fetch('roof_reference_coordinate_mm'))-depth/Math.cos(p.fetch('pitch').to_f*Math::PI/180)
      end
      roof.transformation*Geom::Point3d.new(local.x,local.y,z.mm)
    end

    def plan(walls,roofs)
      raise 'Select at least one existing SBG wall and one skillion roof.' if walls.empty? || roofs.empty?
      parts=[]; warnings=[];uncovered=[]
      data=roofs.map{|r|[r,roof_data(r)]}
      walls.each do |wall|
        raise 'Finish group editing and reset moved/scaled wall containers before fitting.' unless Generators.wall_container_axes_valid?(wall)
        points=Generators.wall_points(wall)
        points.each_cons(2).with_index do |(a,b),index|
          p=SegmentWalls.parameters(wall,index)
          raise 'Fit ordinary wall tops first; existing raked wall tops need review.' unless p.fetch('top_profile','standard')=='standard'
          candidates=data.flat_map do |roof,rp|
            inverse=roof.transformation.inverse
            aa=a.transform(inverse);bb=b.transform(inverse)
            # Use the traced wall footprint, never an overlapping eave extent.
            poly=rp['traced_wall_outline_mm'] || rp.fetch('roof_outline_mm')
            intervals([aa.x.to_mm,aa.y.to_mm],[bb.x.to_mm,bb.y.to_mm],poly).map{|lo,hi|[lo,hi,roof,rp]}
          end
          breaks=([0.0,1.0]+candidates.flat_map{|row|row[0,2]}).sort.uniq
          breaks.each_cons(2) do |lo,hi|
            next if hi-lo<1e-7
            owners=candidates.select{|row| (lo+hi)/2>row[0]-1e-7 && (lo+hi)/2<row[1]+1e-7}
            if owners.empty?
              uncovered<<{wall:wall,index:index,lo:lo,hi:hi}
              next
            end
            if owners.length!=1
              warnings<<"#{wall.name}, segment #{index+1}: overlapping roof ownership"
              next
            end
            roof,rp=owners.first[2,2]
            base=p.fetch('wall_height_mm').to_f+p.fetch('floor_base_offset_mm',0).to_f
            start=a.offset(b-a, a.distance(b)*lo).offset(Z_AXIS,base.mm)
            finish=a.offset(b-a, a.distance(b)*hi).offset(Z_AXIS,base.mm)
            heights=[start,finish].map{|pt|(underside(roof,rp,pt).z-pt.z).to_mm}
            if heights.min < -1.0
              warnings<<"#{wall.name}, segment #{index+1}: roof cuts below the existing wall top"
              next
            end
            next if heights.max<=1.0
            parts<<{wall:wall,index:index,roof:roof,roof_parameters:rp,start:start,finish:finish,heights:heights,parameters:p,lo:lo,hi:hi}
          end
        end
      end
      {parts:parts,warnings:warnings.uniq,uncovered:uncovered}
    end

    # A prism whose variable top and bottom are clipped to the roof profile.
    # Degenerate ends form real triangular solids, rather than zero-area faces.
    def prism(entities,footprint,bottom,top,material)
      low=footprint.map{|pt|Geom::Point3d.new(pt.x,pt.y,bottom.call(pt))}
      high=footprint.map{|pt|Geom::Point3d.new(pt.x,pt.y,top.call(pt))}
      return if high.zip(low).all?{|a,b|a.z<=b.z+0.001.mm}
      faces=[low.reverse,high]+footprint.each_index.map{|i|j=(i+1)%footprint.length;[low[i],low[j],high[j],high[i]]}
      cap=[]
      faces.each do |vertices|
        clipped=[]
        vertices.each_with_index do |a,i|
          b=vertices[(i+1)%vertices.length]
          clipped<<a if a.z>=0
          if (a.z>=0)!=(b.z>=0)
            t=-a.z.to_f/(b.z-a.z);pt=Geom::Point3d.new(a.x+(b.x-a.x)*t,a.y+(b.y-a.y)*t,0)
            clipped<<pt;cap<<pt
          end
        end
        vertices=clipped
        unique=vertices.each_with_object([]){|pt,list|list<<pt unless list.any?{|q|q.distance(pt).to_mm<0.05}}
        next if unique.length<3
        face=entities.add_face(unique)
        next unless face
        face.material=face.back_material=material
      end
      cap=cap.uniq{|pt|pt.to_a.map{|v|v.to_mm.round(4)}}
      if cap.length>=3
        cx=cap.sum(&:x)/cap.length;cy=cap.sum(&:y)/cap.length
        face=entities.add_face(cap.sort_by{|pt|Math.atan2(pt.y-cy,pt.x-cx)})
        face.material=face.back_material=material if face
      end
    end

    def clipped_prism(entities,footprint,low,high,ceiling,material)
      # Clip the footprint where a member would have zero/negative height.
      poly=footprint
      [[lambda{|p|ceiling.call(p)-low.call(p)},0.1.mm]].each do |fn,limit|
        out=[]
        poly.each_with_index do |a,i|
          b=poly[(i+1)%poly.length];va=fn.call(a)-limit;vb=fn.call(b)-limit
          out<<a if va>=0
          if (va>=0)!=(vb>=0)
            t=va/(va-vb);out<<Geom::Point3d.new(a.x+(b.x-a.x)*t,a.y+(b.y-a.y)*t,0)
          end
        end
        poly=out
      end
      return if poly.length<3
      # A roof crossing a flat member creates two top planes. Split at
      # their intersection instead of sending a twisted cap to add_face.
      difference=lambda{|p|high.call(p)-ceiling.call(p)}
      distances=poly.map{|p|difference.call(p)}
      if distances.min < -0.001.mm && distances.max > 0.001.mm
        halves=[1,-1].map do |sign|
          out=[]
          poly.each_with_index do |a,i|
            b=poly[(i+1)%poly.length]
            va=difference.call(a)*sign;vb=difference.call(b)*sign
            out<<a if va>=0
            if (va>=0)!=(vb>=0)
              t=va/(va-vb)
              out<<Geom::Point3d.new(a.x+(b.x-a.x)*t,a.y+(b.y-a.y)*t,0)
            end
          end
          out
        end
        halves.each_with_index do |half,i|
          prism(entities,half,low,i.zero? ? ceiling : high,material) if half.length>=3
        end
        # Remove the shared internal cap, leaving one closed member.
        entities.grep(Sketchup::Face).select do |face|
          face.vertices.all?{|v|difference.call(v.position).abs<0.001.mm}
        end.each(&:erase!)
      else
        prism(entities,poly,low,lambda{|p|[high.call(p),ceiling.call(p)].min},material)
      end
    end

    def member_entities(parent,name)
      g=parent.entities.add_group;g.name=name;g.entities
    end

    def rebuild_linked_returns(model, roof, edge)
      model.entities.grep(Sketchup::Group).each do |wall|
        raw = wall.get_attribute(D, 'roof_infill_json')
        next unless raw
        spec = JSON.parse(raw, exception: false)
        next unless spec.is_a?(Hash) && spec.values_at('trim_lower_roof_pid', 'trim_source_edge') == [roof.persistent_id, edge]
        raise 'Unlock the linked wall return before editing the abutment.' if wall.locked?

        build(model, wall)
      end
    end

    def return_trim(model, wall, spec)
      roof = model.find_entity_by_persistent_id(spec.fetch('trim_lower_roof_pid'))
      return unless roof&.valid? && roof.get_attribute(D, 'kind') == 'skillion_roof'
      parameters = roof_data(roof)
      outline = parameters.fetch('traced_wall_outline_mm')
      edge = spec.fetch('trim_source_edge')
      return unless Array(parameters['source_abutment_edges']).include?(edge)
      a, b = outline.fetch(edge), outline.fetch((edge + 1) % outline.length)
      signed_area = outline.each_with_index.sum do |(x, y), i|
        next_x, next_y = outline[(i + 1) % outline.length]
        x * next_y - y * next_x
      end
      sign = signed_area.positive? ? 1 : -1
      world = wall.transformation
      to_roof = roof.transformation.inverse * world
      {
        distance: lambda do |(x, y)|
          point = to_roof * Geom::Point3d.new(x, y, 0)
          sign * ((b[0]-a[0]) * (point.y.to_mm-a[1]) - (b[1]-a[1]) * (point.x.to_mm-a[0]))
        end,
        height: ->(point) { (world.inverse * underside(roof, parameters, world * point)).z }
      }
    end

    def build(model,wall)
      spec=JSON.parse(wall.get_attribute(D,'roof_infill_json') || wall.get_attribute(D,'footing_infill_json'))
      values=SegmentWalls.parameters(wall,0)
      if spec.key?('ceiling_lining_side')
        values = values.merge(spec['ceiling_lining_side'] == 0 ? {'internal_lining_mm'=>0} : {'external_finish_mm'=>0})
      end
      trim = return_trim(model, wall, spec) if spec['trim_lower_roof_pid']
      wall.entities.clear!
      if trim
        sides = spec['trim_lower_owned_separately'] ? [false] : [true, false]
        sides.each { |lower| build_layers(model, wall, spec, values, trim, lower) }
      else
        build_layers(model, wall, spec, values)
      end
      wall
    end

    def build_layers(model, wall, spec, values, trim = nil, lower = false)
      clip = lambda do |footprint|
        next footprint unless trim
        require_relative 'skillion_return_trim'
        SkillionReturnTrim.split(footprint.map { |point| [point.x.to_f, point.y.to_f] }, &trim.fetch(:distance))
          .fetch(lower ? 0 : 1).map { |x, y| Geom::Point3d.new(x, y, 0) }
      end
      add_prism = lambda do |entities, footprint, bottom, top, material|
        polygon = clip.call(footprint)
        prism(entities, polygon, bottom, top, material) unless polygon.empty?
      end
      add_clipped_prism = lambda do |entities, footprint, bottom, top, ceiling, material|
        polygon = clip.call(footprint)
        clipped_prism(entities, polygon, bottom, top, ceiling, material) unless polygon.empty?
      end
      outer=SegmentWalls.path_local(wall,:outer);inner=SegmentWalls.path_local(wall,:inner)
      if spec['footprint_mm']
        fp=spec['footprint_mm'].map{|xyz|Geom::Point3d.new(xyz.map(&:mm))}
        outer=fp[0,2];inner=[fp[3],fp[2]]
        original_thickness = spec.fetch('original_thickness_mm').to_f
        if spec.key?('original_facade_depth_mm')
          shift = (spec.fetch('original_facade_depth_mm') - values.fetch('external_finish_mm', 0).to_f) / original_thickness
          rails = outer.zip(inner).map do |a, b|
            [Geom.linear_combination(1 - shift, a, shift, b),
             Geom.linear_combination(1 - shift, b, shift, Geom.linear_combination(-1, a, 2, b))]
          end
          outer, inner = rails.transpose
        end
        ratio=values.fetch('overall_thickness_mm').to_f/original_thickness
        inner=outer.zip(inner).map{|a,b|Geom::Point3d.new(a.x+(b.x-a.x)*ratio,a.y+(b.y-a.y)*ratio,0)}
      end
      points=Generators.wall_points_local(wall);length=points[0].distance(points[1])
      slope=(spec['heights_mm'][1]-spec['heights_mm'][0]).mm/length
      ceiling=lambda do |pt|
        h=spec['plane_mm'] ? spec['plane_mm'][0].mm+pt.x*spec['plane_mm'][1]+pt.y*spec['plane_mm'][2] : spec['heights_mm'][0].mm+pt.x*slope
        h = [h, trim.fetch(:height).call(pt)].min if lower
        [h,0.mm].max
      end
      zero=lambda{|_pt|0.mm}
      finish_base = zero
      if (plane = spec['finish_base_plane_mm'])
        finish_base = ->(pt) { [plane[0].mm + pt.x * plane[1] + pt.y * plane[2], 0.mm].max }
      end
      profile=WallAssembly.profile(values,Catalogue.walls.fetch(values['profile_name']))
      internal=values['classification']=='internal'
      default_outer=values['external_finish_material_id'].to_s.empty? || values['external_finish_material_id']=='sbg.material.external.finish.default'
      if internal && default_outer
        name=values['internal_lining_material_name'].to_s.strip
        material=Catalogue.library_material(model,values['internal_lining_material_id'],name.empty? ? 'SB Internal lining' : name,[238,235,222])
      else
        material=Catalogue.library_material(model,values['external_finish_material_id'],values['external_finish_material_name'],internal ? [238,235,222] : [156,98,76])
        material=CladdingColour.material(model,values,material) if wall.get_attribute(D,'roof_infill_json')
      end
      total=values.fetch('overall_thickness_mm').to_f.mm
      strip=lambda do |from,to|
        [outer[0],outer[1],inner[1],inner[0]].each_with_index.map do |pt,i|
          t=(i<2 ? from : to)/total
          a=i==0 || i==3 ? outer[0] : outer[1]
          b=i==0 || i==3 ? inner[0] : inner[1]
          Geom::Point3d.new(a.x+(b.x-a.x)*t,a.y+(b.y-a.y)*t,0)
        end
      end
      if profile[:masonry_leaves_mm]
        depth=0.mm
        profile[:masonry_leaves_mm].each_with_index do |size,i|
          layer=Generators.wall_layer_group(model,wall,"Infill masonry leaf #{i+1}",i.zero? ? 'SB_WALL_EXTERNAL_FINISH' : 'SB_WALL_INTERNAL_MASONRY')
          add_prism.call(layer.entities,strip.call(depth,depth+size.mm),zero,ceiling,material)
          depth+=size.mm+profile[:cavity_mm].to_f.mm
        end
      else
        finish=values['external_finish_mm'].to_f.mm
        lining=values['internal_lining_mm'].to_f.mm
        frame=values['stud_depth_mm'].to_f.mm
        frame_start=total-frame-(spec['original_inner_lining_mm'] || values['internal_lining_mm']).to_f.mm
        external=Generators.wall_layer_group(model,wall,'Infill external finish',values['classification']=='internal' ? 'SB_WALL_INTERNAL_LINING' : 'SB_WALL_EXTERNAL_FINISH')
        add_prism.call(external.entities,strip.call(0.mm,finish),finish_base,ceiling,material) if finish>0
        lining_group=Generators.wall_layer_group(model,wall,'Infill internal lining','SB_WALL_INTERNAL_LINING')
        lining_name=values['internal_lining_material_name'].to_s.strip
        lining_mat=Catalogue.library_material(model,values['internal_lining_material_id'],lining_name.empty? ? 'SB Internal lining' : lining_name,[238,235,222])
        add_prism.call(lining_group.entities,strip.call(total-lining,total),zero,ceiling,lining_mat) if lining>0
        if values['sarking_enabled'] && frame_start>finish
          membrane=Generators.wall_layer_group(model,wall,'Infill sarking','SB_WALL_SARKING')
          mat=Catalogue.library_material(model,values['sarking_or_membrane_material_id'],'SB Wall sarking',[180,180,190])
          add_prism.call(membrane.entities,strip.call(frame_start-1.mm,frame_start),zero,ceiling,mat)
        end
        if values['insulation_enabled']
          insulation=Generators.wall_layer_group(model,wall,'Infill insulation','SB_WALL_INSULATION')
          mat=Catalogue.library_material(model,values['insulation_material_id'],'SB Wall insulation',[230,210,120])
          add_prism.call(insulation.entities,strip.call(frame_start,frame_start+frame),zero,ceiling,mat)
        end
        framing=Generators.wall_layer_group(model,wall,'Infill wall framing','SB_WALL_FRAMING')
        timber=LibraryAdapter.framing_record(values)
        wood=Catalogue.library_material(model,timber['id'],timber['name'],[186,151,105])
        width=values.fetch('stud_width_mm',45).to_f.mm
        bottom_count=values.fetch('bottom_plate_count',1).to_i
        top_count=values.fetch('top_plate_count',2).to_i
        section=strip.call(frame_start,frame_start+frame)
        fitted_ends = trim || spec['marked_return_cut'] || wall.get_attribute(D, 'roof_step_key')
        member_footprint = lambda do |left, right|
          unless fitted_ends
            next section.map.with_index { |pt,i| Geom::Point3d.new(i==0 || i==3 ? left : right,pt.y,0) }
          end
          require_relative 'skillion_return_trim'
          coordinates = section.map { |point| [point.x.to_f, point.y.to_f] }
          bounded = SkillionReturnTrim.split(coordinates) { |(x,_)| x-left }.first
          SkillionReturnTrim.split(bounded) { |(x,_)| right-x }.first.map { |x,y| Geom::Point3d.new(x,y,0) }
        end
        bottom_count.times do |i|
          add_clipped_prism.call(member_entities(framing, "Bottom plate #{i+1}"),section,lambda{|_|i*width},lambda{|_|(i+1)*width},ceiling,wood)
        end
        top_count.times do |i|
          # Clip sloping plates at the infill base; do not extend into the parent wall.
          add_prism.call(member_entities(framing, "Raking top plate #{i+1}"),section,lambda{|p|ceiling.call(p)-(i+1)*width},lambda{|p|ceiling.call(p)-i*width},wood)
        end
        spacing=values.fetch('stud_spacing_mm',600).to_f.mm
        xs=[width/2,length-width/2];x=spacing
        while x<length-width;xs<<x;x+=spacing;end
        xs=xs.sort.uniq
        nog_spacing=values.fetch('nog_spacing_mm',1350).to_f.mm
        level=nog_spacing
        while values.fetch('nogs_enabled',true) && level < spec['heights_mm'].max.mm
          xs.each_cons(2) do |left_stud,right_stud|
            left=left_stud+width/2;right=right_stud-width/2
            next if right<=left
            fp=member_footprint.call(left,right)
            add_clipped_prism.call(member_entities(framing, "Nogging"),fp,lambda{|_|level},lambda{|_|level+width},lambda{|pt|ceiling.call(pt)-top_count*width},wood)
          end
          level+=nog_spacing
        end
        xs.each do |at|
          left=[at-width/2,0.mm].max;right=[at+width/2,length].min
          fp=member_footprint.call(left,right)
          stud_top=lambda{|p|[ceiling.call(p)-top_count*width,0.mm].max}
          add_clipped_prism.call(member_entities(framing, "Stud"),fp,lambda{|_|bottom_count*width},stud_top,stud_top,wood)
        end
      end
      if framing
        framing.entities.grep(Sketchup::Group).each{|g|g.erase! if g.entities.length.zero?}
      end
      wall.entities.grep(Sketchup::Group).each{|g|g.set_attribute(D,'wall_segment_index',0)}
      wall
    end

    def marked_return_cut(roof, parameters, at, outer, inner)
      outline = parameters['traced_wall_outline_mm']
      return unless outline
      flatten = ->(point) { Geom::Point3d.new(point.x, point.y, at.z) }
      edges = Array(parameters['source_abutment_edges']).filter_map do |index|
        endpoints = [outline.fetch(index), outline.fetch((index + 1) % outline.length)]
        a, b = endpoints.map { |x,y| flatten.call(roof.transformation * Geom::Point3d.new(x.mm,y.mm,0)) }
        direction = b-a
        next unless direction.length > 1.mm
        station = (at-a).dot(direction.normalize)
        [a,b] if station >= -1.mm && station <= direction.length + 1.mm && at.distance_to_line([a,b]) < 1.mm
      end
      return unless edges.one?
      intersections = [outer,inner].map do |rail|
        Geom.intersect_line_line(rail.map(&flatten), edges.first)
      end
      return unless intersections.all?
      intersections
    end

    def apply(model,result, manage_operation: true)
      raise result[:warnings].join("\n") unless result[:warnings].empty?
      raise 'No upper infills are needed for the selected walls.' if result[:parts].empty?
      model.start_operation('Fit selected walls to skillion roofs',true) if manage_operation
      begin
        created=result[:parts].map do |part|
          key=[part[:wall].persistent_id,part[:index],part[:roof].persistent_id,part[:lo].round(6),part[:hi].round(6)].join(':')
          wall=model.entities.grep(Sketchup::Group).find{|g|g.get_attribute(D,'roof_infill_key')==key}
          unless wall
            wall=model.entities.add_group
            tr=Generators.wall_transform_from_world_points([part[:start],part[:finish]])
            pts=[part[:start],part[:finish]].map{|pt|pt.transform(tr.inverse)}
            wall.transformation=tr;wall.layer=model.layers['Layer0']
            {'kind'=>'wall','profile'=>part[:parameters]['profile_name'],'external_side'=>part[:wall].get_attribute(D,'external_side'),
              'centreline_mm'=>pts.map{|pt|pt.to_a.map(&:to_mm)}.to_json,'container_transform_json'=>tr.to_a.to_json,
              'openings_json'=>'[]','wall_parameters_json'=>part[:parameters].merge('wall_height_mm'=>part[:heights].max,'top_profile'=>'standard','floor_base_offset_mm'=>0).to_json,
              'roof_infill_key'=>key,'roof_infill_parent_pid'=>part[:wall].persistent_id,'roof_infill_roof_pid'=>part[:roof].persistent_id}.each{|k,v|wall.set_attribute(D,k,v)}
          end
          level_id=TraceViewModes.presentation_entity_level(model,part[:wall])
          BuildingContext.stamp(wall,BuildingContext.inherited(model,part[:wall])) if defined?(BuildingContext)
          wall.set_attribute(D,'level_id',level_id) unless level_id.to_s.empty?
          if part[:parameters]['classification']=='internal'
            setup=JSON.parse(model.get_attribute(D,'trace_setup_json','{}')) rescue {}
            level_index=Array(setup['levels']).index { |row|row['id'].to_s==level_id.to_s }
            model.pages.each do |page|
              key=page.get_attribute(D,'scene_key').to_s
              page.set_drawingelement_visibility(wall,false) if key=='roof_structure' || (key.match?(/\A(?:plan|structure)_\d+\z/) && key.split('_').last.to_i!=level_index)
            end
          end
          wall.name="Roof-fitted infill - #{part[:wall].name} - #{part[:index]+1}"
          tr=wall.transformation
          origin=tr.origin
          height_at=lambda{|pt|(underside(part[:roof],part[:roof_parameters],pt).z-part[:start].z).to_mm}
          c=height_at.call(origin)
          ax=(height_at.call(tr*Geom::Point3d.new(1000.mm,0,0))-c)/1000.0
          ay=(height_at.call(tr*Geom::Point3d.new(0,1000.mm,0))-c)/1000.0
          outer=SegmentWalls.path(part[:wall],:outer)[part[:index],2]
          inner=SegmentWalls.path(part[:wall],:inner)[part[:index],2]
          lerp=lambda{|a,b,t|Geom::Point3d.new(a.x+(b.x-a.x)*t,a.y+(b.y-a.y)*t,part[:start].z)}
          footprint = [lerp.call(*outer,part[:lo]),lerp.call(*outer,part[:hi]),
                       lerp.call(*inner,part[:hi]),lerp.call(*inner,part[:lo])]
          matched_cut = false
          result[:parts].each do |other|
            next unless other[:wall] == part[:wall] && other[:index] == part[:index] && other[:roof] != part[:roof]
            starts_here = (other[:hi]-part[:lo]).abs < 1e-6
            ends_here = (other[:lo]-part[:hi]).abs < 1e-6
            next unless starts_here || ends_here
            at = starts_here ? part[:start] : part[:finish]
            current_z = underside(part[:roof],part[:roof_parameters],at).z
            other_z = underside(other[:roof],other[:roof_parameters],at).z
            next if (current_z-other_z).abs <= 1.mm
            lower, rp = current_z < other_z ? part.values_at(:roof,:roof_parameters) : other.values_at(:roof,:roof_parameters)
            cut = marked_return_cut(lower, rp, at, outer, inner)
            next unless cut
            matched_cut = true
            if starts_here
              footprint[0], footprint[3] = cut
            else
              footprint[1], footprint[2] = cut
            end
          end
          fp = footprint.map { |pt| pt.transform(tr.inverse).to_a.map(&:to_mm) }
          spec = {'heights_mm'=>part[:heights],'plane_mm'=>[c,ax,ay],'footprint_mm'=>fp,
                  'original_thickness_mm'=>part[:parameters]['overall_thickness_mm'],
                  'parent_pid'=>part[:wall].persistent_id,'roof_pid'=>part[:roof].persistent_id}
          spec['marked_return_cut'] = true if matched_cut
          wall.set_attribute(D,'roof_infill_json',spec.to_json)
          build(model,wall)
        end
        model.commit_operation if manage_operation
        model.selection.clear;model.selection.add(created)
        created
      rescue StandardError
        model.abort_operation if manage_operation;raise
      end
    end

    def start(walls=nil)
      model=Sketchup.active_model
      walls ||= model.selection.grep(Sketchup::Group).select{|g|g.get_attribute(D,'kind')=='wall' && !g.get_attribute(D,'roof_infill_json')}
      raise 'Select the walls to fit before choosing this command.' if walls.empty?
      raise 'Exit group editing before fitting walls.' if model.active_path
      @picker=RoofPicker.new(walls)
      model.select_tool(@picker)
    rescue StandardError=>error
      UI.messagebox(error.message)
    end

    class RoofPicker
      def initialize(walls);@walls=walls;@roofs=[];@preview=nil;end
      def activate
        Sketchup.active_model.selection.clear
        Sketchup.status_text='Click the skillion roof or roofs, then Enter to fit the wall. Esc cancels.'
        Sketchup.active_model.active_view.invalidate
      end
      def onLButtonDown(_flags,x,y,view)
        h=view.pick_helper;h.do_pick(x,y)
        roof=h.path_at(0)&.find{|e|e.is_a?(Sketchup::Group)&&e.get_attribute(D,'kind')=='skillion_roof'}
        return unless roof
        @roofs.include?(roof) ? @roofs.delete(roof) : @roofs<<roof
        model=Sketchup.active_model
        model.selection.clear;model.selection.add(@roofs)
        @preview=SkillionWallInfills.plan(@walls,@roofs) unless @roofs.empty?
        @preview=nil if @roofs.empty?
        view.invalidate
      rescue StandardError=>error
        @preview=nil;Sketchup.status_text=error.message;view.invalidate
      end
      def onMouseMove(_flags,x,y,view)
        h=view.pick_helper;h.do_pick(x,y)
        @hover=h.path_at(0)&.find{|e|e.is_a?(Sketchup::Group)&&e.get_attribute(D,'kind')=='skillion_roof'}
        view.invalidate
      end
      def onKeyDown(key,_repeat,_flags,view)
        return false unless key==13
        @preview=SkillionWallInfills.plan(@walls,@roofs)
        SkillionWallInfills.apply(Sketchup.active_model,@preview)
        Sketchup.active_model.select_tool(nil)
        true
      rescue StandardError=>error
        @preview=nil;UI.messagebox(error.message);true
      end
      def draw(view)
        message="Click skillion roofs — #{@roofs.length} selected. Enter fits wall; Esc cancels"
        view.draw_text([20,20],message,size:16,color:'black')
        highlighter=ToolPalette::Picker.new('')
        (@roofs+[@hover]).compact.uniq.select(&:valid?).each{|roof|highlighter.draw_actual_geometry(view,roof)}
        return unless @preview
        view.drawing_color='cyan';view.line_width=4
        @preview[:parts].each do |p|
          view.draw(GL_LINE_STRIP,p[:start],p[:start].offset(Z_AXIS,p[:heights][0].mm),p[:finish].offset(Z_AXIS,p[:heights][1].mm),p[:finish])
        end
      end
      def onCancel(_reason,view);Sketchup.active_model.select_tool(nil);view.invalidate;end
    end
  end
end
