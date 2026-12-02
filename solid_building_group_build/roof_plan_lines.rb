module SolidBuildingGroupBuild
  module RoofPlanLines
    extend self
    TAG='SB_ROOF_LOWER_PLAN_LINES'
    ROLE='lower_roof_plan_lines'
    SPACING_MM=150.0
    ROOF_PLAN_TAG='SB_ROOF_PLAN_SYMBOLIC_LINES'
    ROOF_PLAN_ROLE='roof_plan_symbolic_lines'
    WALL_BELOW_TAG='SB_ROOF_PLAN_WALL_BELOW'
    WALL_BELOW_ROLE='roof_wall_below_projection'

    def added_layer_lift(parameters,normal_z)
      if parameters['layer_stack']
        layout=RoofAddedLayers.stack(parameters,normal_z:normal_z)
        return ((layout['end_mm']-layout['layers']['covering']['end_mm'])/normal_z).mm
      end
      Array(parameters['roof_recorded_layers']).select{|row|row['enabled']!=false && row['representation']=='drawn' && row['position']=='above_covering'}.sum{|row|Float(row['thickness_mm'])/normal_z}.mm
    end

    # Symbolic sheet ribs, not physical roof members or quantity geometry.
    def build(model, roof, parameters, tag_name: TAG, role: ROLE, scene_key: 'plan_1')
      entities=roof.is_a?(Sketchup::Group) ? roof.entities : roof.definition.entities
      cover=entities.grep(Sketchup::Group).find{|g|g.layer.name=='SB_ROOF_COVERING'}
      return nil unless cover
      axis=parameters['slope_axis']
      return nil unless [0,1].include?(axis)
      cross=1-axis
      face=cover.entities.grep(Sketchup::Face).select{|f|f.normal.z.abs>0.5}.max_by{|f|f.bounds.center.z}
      raise 'Roof plan line source has no top face' unless face
      tr=cover.transformation
      polygon=face.outer_loop.vertices.map{|v|v.position.transform(tr)}
      normal=face.normal.transform(tr)
      origin=polygon.first
      lift=added_layer_lift(parameters,normal.z.abs)
      height=lambda{|x,y|origin.z-(normal.x*(x-origin.x)+normal.y*(y-origin.y))/normal.z+1.mm+lift}
      tag=model.layers[tag_name] || model.layers.add(tag_name)
      tag.page_behavior=LAYER_HIDDEN_BY_DEFAULT|LAYER_IS_HIDDEN_ON_NEW_PAGES
      tag.line_style=model.line_styles['Solid Basic']
      mat=model.materials['SBG roof plan fine grey']
      unless mat
        mat=model.materials.add('SBG roof plan fine grey')
        mat.color=Sketchup::Color.new(175,175,175)
      end
      previous=entities.grep(Sketchup::Group).select{|g|g.get_attribute('SBG','role')==role}
      group=entities.add_group
      group.name='SBG lower roof plan - symbolic corrugation'
      group.layer=tag
      group.set_attribute('SBG','role',role)
      group.set_attribute('SBG','spacing_mm',SPACING_MM)
      step=SPACING_MM.mm
      lo,hi=polygon.map{|p|p[cross]}.minmax
      at=(lo/step).ceil*step
      count=0
      while at<hi-0.01.mm
        intersections=[]
        polygon.each_with_index do |a,i|
          b=polygon[(i+1)%polygon.size]
          next unless (a[cross]<=at && at<b[cross]) || (b[cross]<=at && at<a[cross])
          intersections<<a[axis]+(at-a[cross])*(b[axis]-a[axis])/(b[cross]-a[cross])
        end
        raise 'Unpaired roof boundary intersection' unless intersections.size.even?
        intersections.sort.each_slice(2) do |start,finish|
          next if finish-start<2.mm
          a=[0,0];b=[0,0];a[cross]=b[cross]=at;a[axis]=start+0.5.mm;b[axis]=finish-0.5.mm
          edge=group.entities.add_line([a[0],a[1],height.call(*a)],[b[0],b[1],height.call(*b)])
          edge.material=mat
          count+=1
        end
        at+=step
      end
      entities.erase_entities(previous) unless previous.empty?
      model.pages.each{|p|p.set_visibility(tag,p.get_attribute('solid_building_group_build','scene_key')==scene_key)}
      tag.visible=model.pages.selected_page&.get_attribute('solid_building_group_build','scene_key')==scene_key
      group
    end

    # Compound roofs store their sheet faces directly in the roof group rather
    # than in an SB_ROOF_COVERING child. Generate the same approved symbolic
    # corrugation, clipped independently to each pitched roof face.
    def build_compound(model, roof, parameters: nil, tag_name: TAG, role: ROLE, scene_key: 'plan_1')
      parameters ||= JSON.parse(roof.get_attribute('solid_building_group_build','compound_parameters_json','{}'))
      entities=roof.entities
      faces=entities.grep(Sketchup::Face).select{|f|f.layer.name=='SB_ROOFS' && f.normal.z>0.05}
      return nil if faces.empty?
      tag=model.layers[tag_name] || model.layers.add(tag_name)
      tag.page_behavior=LAYER_HIDDEN_BY_DEFAULT|LAYER_IS_HIDDEN_ON_NEW_PAGES
      tag.line_style=model.line_styles['Solid Basic']
      mat=model.materials['SBG roof plan fine grey']
      unless mat
        mat=model.materials.add('SBG roof plan fine grey')
        mat.color=Sketchup::Color.new(175,175,175)
      end
      previous=entities.grep(Sketchup::Group).select{|g|g.get_attribute('SBG','role')==role}
      group=entities.add_group
      group.name='SBG lower roof plan - symbolic corrugation'
      group.layer=tag
      group.set_attribute('SBG','role',role)
      group.set_attribute('SBG','spacing_mm',SPACING_MM)
      count=0
      step=SPACING_MM.mm
      faces.each do |face|
        polygon=face.outer_loop.vertices.map(&:position)
        normal=face.normal
        # Direction of maximum fall in plan, with its perpendicular used as the
        # globally stable spacing coordinate.
        along=Geom::Vector3d.new(-normal.x,-normal.y,0)
        next if along.length<0.001
        along.normalize!
        cross=Geom::Vector3d.new(-along.y,along.x,0)
        origin=polygon.first
        project=lambda{|p,v|(p-ORIGIN).dot(v)}
        height=lambda do |x,y|
          origin.z-(normal.x*(x-origin.x)+normal.y*(y-origin.y))/normal.z+1.mm+added_layer_lift(parameters,normal.z.abs)
        end
        lo,hi=polygon.map{|p|project.call(p,cross)}.minmax
        at=(lo/step).ceil*step
        while at<hi-0.01.mm
          intersections=[]
          polygon.each_with_index do |a,i|
            b=polygon[(i+1)%polygon.length]
            ca=project.call(a,cross);cb=project.call(b,cross)
            next unless (ca<=at && at<cb) || (cb<=at && at<ca)
            aa=project.call(a,along);ab=project.call(b,along)
            intersections << aa+(at-ca)*(ab-aa)/(cb-ca)
          end
          intersections.sort.each_slice(2) do |start,finish|
            next unless finish && finish-start>=2.mm
            p1=ORIGIN.offset(along,start+0.5.mm).offset(cross,at)
            p2=ORIGIN.offset(along,finish-0.5.mm).offset(cross,at)
            e=group.entities.add_line([p1.x,p1.y,height.call(p1.x,p1.y)],[p2.x,p2.y,height.call(p2.x,p2.y)])
            e.material=mat
            count+=1
          end
          at+=step
        end
      end
      entities.erase_entities(previous) unless previous.empty?
      group.set_attribute('SBG','edge_count',count)
      model.pages.each{|p|p.set_visibility(tag,p.get_attribute('solid_building_group_build','scene_key')==scene_key)}
      tag.visible=model.pages.selected_page&.get_attribute('solid_building_group_build','scene_key')==scene_key
      group
    end

    # Build the approved roof-plan graphics from the stored compound-roof
    # geometry. This is presentation linework only; it does not alter a roof.
    def build_roof_plan(model)
      roofs=model.entities.grep(Sketchup::Group).select do |group|
        group.get_attribute('solid_building_group_build','compound_parameters_json') ||
          group.get_attribute('solid_building_group_build','kind') == 'skillion_roof'
      end
      roofs.each do |roof|
        if roof.get_attribute('solid_building_group_build','compound_parameters_json')
          build_compound(model,roof,tag_name:ROOF_PLAN_TAG,role:ROOF_PLAN_ROLE,scene_key:'roof_plan')
        else
          spec=JSON.parse(roof.get_attribute('solid_building_group_build','gable_parameters_json','{}'))
          build(model,roof,spec,tag_name:ROOF_PLAN_TAG,role:ROOF_PLAN_ROLE,scene_key:'roof_plan')
        end
      end
      build_wall_below(model,roofs)
      {roofs:roofs.length,wall_segments:model.entities.grep(Sketchup::Group)
        .find{|g|g.get_attribute('SBG','role')==WALL_BELOW_ROLE}
        &.entities&.grep(Sketchup::Edge)&.length.to_i}
    end

    def point_inside_polygon?(point,polygon)
      x,y=point
      inside=false
      polygon.each_with_index do |a,index|
        b=polygon[(index+1)%polygon.length]
        inside=!inside if (a[1]>y)!=(b[1]>y) && x<(b[0]-a[0])*(y-a[1])/(b[1]-a[1])+a[0]
      end
      inside
    end

    def build_wall_below(model,roof_groups)
      roofs=roof_groups.filter_map do |group|
        raw=group.get_attribute('solid_building_group_build','compound_parameters_json') ||
          group.get_attribute('solid_building_group_build','gable_parameters_json')
        next unless raw
        spec=JSON.parse(raw)
        perimeter=spec['perimeter_mm'] || spec['roof_outline_mm']
        walls=spec['finished_wall_footprint_mm'] || spec['wall_footprint_mm'] || spec['traced_wall_outline_mm']
        next unless perimeter&.length.to_i>=3 && walls&.length.to_i>=3
        {
          polygon:perimeter.map{|p|[p[0].to_f,p[1].to_f]},
          walls:walls.map{|p|[p[0].to_f,p[1].to_f]},
          height_mm:group.bounds.max.z.to_mm
        }
      end
      return nil if roofs.empty?

      segments={}
      roofs.each do |roof|
        blockers=roofs.select{|other|other[:height_mm]>roof[:height_mm]+100.0}.map{|other|other[:polygon]}
        boundaries=[roof[:polygon],*blockers]
        roof[:walls].each_with_index do |a,index|
          b=roof[:walls][(index+1)%roof[:walls].length]
          dx=b[0]-a[0];dy=b[1]-a[1]
          next if dx.abs+dy.abs<0.01
          positions=[0.0,1.0]
          boundaries.each do |polygon|
            polygon.each_with_index do |c,edge_index|
              d=polygon[(edge_index+1)%polygon.length]
              ex=d[0]-c[0];ey=d[1]-c[1]
              denominator=dx*ey-dy*ex
              next if denominator.abs<0.000001
              t=((c[0]-a[0])*ey-(c[1]-a[1])*ex)/denominator
              u=((c[0]-a[0])*dy-(c[1]-a[1])*dx)/denominator
              positions<<t if t>0.0 && t<1.0 && u>=0.0 && u<=1.0
            end
          end
          positions.sort.uniq.each_cons(2) do |first,last|
            middle=[a[0]+dx*(first+last)/2.0,a[1]+dy*(first+last)/2.0]
            next unless point_inside_polygon?(middle,roof[:polygon])
            next if blockers.any?{|polygon|point_inside_polygon?(middle,polygon)}
            p1=[a[0]+dx*first,a[1]+dy*first]
            p2=[a[0]+dx*last,a[1]+dy*last]
            key=[p1,p2].map{|point|point.map{|number|number.round(3)}}.sort
            segments[key]=[p1,p2]
          end
        end
      end

      old=model.entities.grep(Sketchup::Group).select{|g|g.get_attribute('SBG','role')==WALL_BELOW_ROLE}
      tag=model.layers[WALL_BELOW_TAG] || model.layers.add(WALL_BELOW_TAG)
      tag.line_style=model.line_styles['Short dash']
      tag.page_behavior=LAYER_HIDDEN_BY_DEFAULT|LAYER_IS_HIDDEN_ON_NEW_PAGES
      material=model.materials['SBG roof wall below red'] || model.materials.add('SBG roof wall below red')
      material.color=Sketchup::Color.new(210,0,0)
      group=model.entities.add_group
      group.name='SBG Roof plan - outside walls below'
      group.layer=tag
      group.set_attribute('SBG','role',WALL_BELOW_ROLE)
      z=roofs.map{|roof|roof[:height_mm]}.max+10.0
      segments.each_value do |pair|
        edge=group.entities.add_line(*pair.map{|x,y|Geom::Point3d.new(x.mm,y.mm,z.mm)})
        edge.material=material
      end
      model.entities.erase_entities(old) unless old.empty?
      model.pages.each{|page|page.set_visibility(tag,page.get_attribute('solid_building_group_build','scene_key')=='roof_plan')}
      tag.visible=model.pages.selected_page&.get_attribute('solid_building_group_build','scene_key')=='roof_plan'
      group
    end
  end
end
