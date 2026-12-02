require 'json'
module SolidBuildingGroupBuild
  module OverheadPlanOutlines
    extend self
    D='solid_building_group_build'
    PREFIX='SBG Overhead - Plan '
  def boundary(polygons)
    xs=polygons.flatten(1).map{|p|p[0].round(5)}.uniq.sort
    ys=polygons.flatten(1).map{|p|p[1].round(5)}.uniq.sort
    occupied={}
    (0...xs.size-1).each do |i|
      (0...ys.size-1).each do |j|
        pt=Geom::Point3d.new((xs[i]+xs[i+1])/2,(ys[j]+ys[j+1])/2,0)
        occupied[[i,j]]=polygons.any?{|poly|Geom.point_in_polygon_2D(pt,poly.map{|p|Geom::Point3d.new(p[0],p[1],0)},true)}
      end
    end
    edges=[]
    occupied.each do |(i,j),inside|
      next unless inside
      edges<<[[xs[i],ys[j]],[xs[i+1],ys[j]]] unless occupied[[i,j-1]]
      edges<<[[xs[i+1],ys[j]],[xs[i+1],ys[j+1]]] unless occupied[[i+1,j]]
      edges<<[[xs[i+1],ys[j+1]],[xs[i],ys[j+1]]] unless occupied[[i,j+1]]
      edges<<[[xs[i],ys[j+1]],[xs[i],ys[j]]] unless occupied[[i-1,j]]
    end
    # Merge collinear adjacent segments for an uninterrupted dash pattern.
    grouped=edges.group_by{|a,b|a[1]==b[1] ? [:h,a[1]] : [:v,a[0]]}
    grouped.flat_map do |(axis,k),pairs|
      spans=pairs.map{|a,b|axis==:h ? [a[0],b[0]].minmax : [a[1],b[1]].minmax}.sort
      merged=[]
      spans.each{|a,b|if merged.any? && (merged[-1][1]-a).abs<0.0001;merged[-1][1]=b;else;merged<<[a,b];end}
      merged.map{|a,b|axis==:h ? [[a,k],[b,k]] : [[k,a],[k,b]]}
    end
  end

    # Only complete compound covers wholly above the cut can use their saved
    # footprint. Inserts and cut-through roofs retain the face-based path.
    def compound_perimeter(roof, faces, transform, cut_mm)
      raw=roof.get_attribute(D,'compound_parameters_json')
      return nil unless raw && roof.get_attribute(D,'roof_surface_complete') == true && !faces.empty?
      parameters=JSON.parse(raw)
      return nil unless Array(parameters['insert_gables']).empty?
      points=Array(parameters['perimeter_mm']).map{|xyz|Geom::Point3d.new(xyz.map(&:mm)).transform(transform)}
      return nil if points.length<4 || points.any?{|p|p.z.to_mm<=cut_mm}
      return nil unless faces.all?{|face|face.outer_loop.vertices.all?{|v|v.position.transform(transform).z.to_mm>cut_mm}}
      polygon=points.map{|p|[p.x,p.y]}
      return nil unless polygon.each_with_index.all?{|a,i|b=polygon[(i+1)%polygon.length];(a[0]-b[0]).abs<0.001 || (a[1]-b[1]).abs<0.001}
      expected=polygon.each_with_index.sum{|a,i|b=polygon[(i+1)%polygon.length];a[0]*b[1]-b[0]*a[1]}.abs/2.0
      actual=faces.sum do |face|
        xy=face.outer_loop.vertices.map{|v|p=v.position.transform(transform);[p.x,p.y]}
        xy.each_with_index.sum{|a,i|b=xy[(i+1)%xy.length];a[0]*b[1]-b[0]*a[1]}.abs/2.0
      end
      return nil if (actual-expected).abs>[1.0/(25.4**2),expected*0.00001].max
      polygon
    rescue JSON::ParserError, ArgumentError, TypeError
      nil
    end

    def specs(model, objects, levels, index, cut_mm)
      next_level=levels[index+1]
      if next_level
        walls=objects.select do |g|
          next false unless g.get_attribute(D,'kind')=='wall'
          p=JSON.parse(g.get_attribute(D,'wall_parameters_json','{}'))
          p['classification']=='external' && (SceneTool.base(g,objects)-next_level).abs<100 &&
            Generators.wall_points(g).first.distance(Generators.wall_points(g).last).to_mm<0.01
        end
        raise 'Upper-floor external perimeter missing; outline needs review' if walls.empty?
        walls.map do |wall|
          pts=SegmentWalls.path(wall,:outer)
          [wall.name,pts.each_cons(2).map{|a,b|[[a.x,a.y],[b.x,b.y]]},[wall.persistent_id]]
        end
      else
        roofs=objects.select{|g|g.get_attribute(D,'kind').to_s.include?('roof')}
        polygons=[];ids=[]
        roofs.each do |roof|
          cover=roof.entities.grep(Sketchup::Group).find{|g|g.layer.name=='SB_ROOF_COVERING'}
          if cover
            tr=roof.transformation*cover.transformation
            faces=cover.entities.grep(Sketchup::Face).select{|f|f.normal.transform(tr).z.abs>0.5}
            faces=[faces.max_by{|f|f.bounds.center.transform(tr).z}].compact
          else
            # Current compound roofs keep their covering faces directly in the
            # roof assembly on SB_ROOFS. Project every upward covering face;
            # the internal hips cancel when boundary() unions the polygons.
            tr=roof.transformation
            faces=roof.entities.grep(Sketchup::Face).select do |f|
              f.layer.name=='SB_ROOFS' && f.normal.transform(tr).z>0.5
            end
            perimeter=compound_perimeter(roof,faces,tr,cut_mm)
            if perimeter
              polygons<<perimeter;ids<<roof.persistent_id
              next
            end
          end
          faces.each do |face|
            points=face.outer_loop.vertices.map{|v|v.position.transform(tr)}
            next unless points.map(&:z).min.to_mm>cut_mm
            polygons<<points.map{|p|[p.x,p.y]};ids<<roof.persistent_id
          end
        end
        raise 'Roof covering above plan missing; outline needs review' if polygons.empty?
        outline=boundary(polygons)
        raise 'Non-orthogonal roof outline requires review' unless outline.all?{|a,b|(a[0]-b[0]).abs<0.001 || (a[1]-b[1]).abs<0.001}
        [['Roof above',outline,ids.uniq]]
      end
    end

    # Called within the Scene Tool operation, before scene visibility is captured.
    def generate_for_plan(model, objects, levels, index, cut_mm)
      data=specs(model,objects,levels,index,cut_mm)
      tag=model.layers.add(PREFIX+index.to_s)
      tag.line_style=model.line_styles['Short dash']
      tag.page_behavior=LAYER_HIDDEN_BY_DEFAULT|LAYER_IS_HIDDEN_ON_NEW_PAGES
      material=model.materials['SBG approved overhead blue']
      unless material
        material=model.materials.add('SBG approved overhead blue')
        material.color=Sketchup::Color.new(125,145,195)
      end
      old=model.entities.grep(Sketchup::Group).select{|g|g.get_attribute('SBG','role')=='overhead_outline' && g.get_attribute('SBG','plan_index')==index}
      fresh=data.map do |name,segments,ids|
        group=model.entities.add_group
        group.name="SBG #{name} - overhead outline"
        group.layer=tag
        group.set_attribute('SBG','role','overhead_outline')
        group.set_attribute('SBG','plan_index',index)
        group.set_attribute('SBG','source_ids',ids)
        segments.each{|a,b|edge=group.entities.add_line([a[0],a[1],(cut_mm-2).mm],[b[0],b[1],(cut_mm-2).mm]);edge.material=material}
        group
      end
      model.entities.erase_entities(old) unless old.empty?
      key="plan_#{index}"
      page=model.pages.find{|p|p.get_attribute(D,'scene_key')==key}
      unless page
        page=model.pages.add(SceneTool.label(index)+' plan')
        page.set_attribute(D,'scene_key',key)
      end
      model.pages.each{|p|p.set_visibility(tag,p.get_attribute(D,'scene_key')==key)}
      fresh
    end
  end
end
