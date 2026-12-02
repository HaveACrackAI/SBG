# frozen_string_literal: true
module SolidBuildingGroupBuild
  module RoofFinish
    extend self
    def plain_material(model,source)
      return source unless source && source.texture
      name="#{source.name} — flat folded finish"
      mat=model.materials[name]
      return mat if mat

      mat=model.materials.add(name)
      mat.color=source.color;mat.alpha=source.alpha;mat.texture=nil
      mat
    end
    def folded(parent,name,profiles,material,tag)
      material=plain_material(Sketchup.active_model,material)
      g=parent.entities.add_group;g.name=name
      m=Sketchup.active_model;g.layer=m.layers[tag] || m.layers.add(tag)
      pts=profiles.map{|profile|profile.map{|xyz|Geom::Point3d.new(xyz.map(&:mm))}}
      g.entities.add_face(pts[0]);g.entities.add_face(pts[1])
      pts[0].size.times{|i|j=(i+1)%pts[0].size;g.entities.add_face(pts[0][i],pts[0][j],pts[1][j],pts[1][i])}
      g.entities.grep(Sketchup::Face).each{|f|f.material=material;f.back_material=material}
      raise "Non-solid finish: #{name}" unless g.manifold?
      g.set_attribute('solid_building_group_build','scope','SBG folded-metal presentation assembly; fabrication and fixings require detailing')
      g
    end
    def fascia(parent,a,b,inside,top_a,top_b,depth,material)
      depths=depth.is_a?(Array) ? depth : [depth,depth]
      profiles=[[a,top_a],[b,top_b]].each_with_index.map do |(pt,z),i|
        dep=depths[i]
        section=[[0,0],[33,0],[33,-1],[1,-1],[1,-dep+1],[33,-dep+1],[33,-dep],[0,-dep]]
        section.map{|u,h|[pt[0]+inside[0]*u,pt[1]+inside[1]*u,z+h]}
      end
      folded(parent,'SBG Colorbond folded fascia / barge',profiles,material,'SB_ROOF_FASCIA')
    end
    def flashings(model,parent,p)
      material=RoofDetails.material_for(model,p,'barge','SB Colorbond flashings',p['roof_material_id'])
      runs = (p['finish_flashing_runs'] || []).flat_map do |run|
        next [run] unless run.key?('skillion_action_source_edge')
        clipped_abutment_runs(model, p, run)
      end
      runs.each do |run|
        a,b=run.values_at('a','b');n=run.fetch('inward');width=run.fetch('width_mm',0);top=run['top_mm']
        z=lambda{|pt|p['roof_reference_z_mm']+Math.tan(p['pitch'].degrees)*p['slope_sign']*(pt[p['slope_axis']]-p['roof_reference_coordinate_mm'])}
        profiles=[a,b].map do |pt|
          roofpt=[pt[0]+n[0]*(width+160),pt[1]+n[1]*(width+160)];roofz=z.call(roofpt)+2
          if run['cap_only']
            section=[[-10,top-50],[-10,top+2],[width+10,top+2],[width+10,top-50],[width+9,top-50],[width+9,top+1],[-9,top+1],[-9,top-50]]
          elsif top
            section=[[-10,top-30],[-10,top+2],[width+10,top+2],[width+10,roofz],[width+160,roofz],[width+160,roofz-1],[width+9,roofz-1],[width+9,top+1],[-9,top+1],[-9,top-30]]
          else
            rz=z.call(pt)+2
            rise=run.fetch('upstand_mm',150)
            section=[[0,rz+rise],[1,rz+rise],[1,rz],[160,roofz],[160,roofz-1],[0,rz-1]]
          end
          section.map{|u,h|[pt[0]+n[0]*u,pt[1]+n[1]*u,h]}
        end
        folded(parent,run.fetch('name','SBG parapet / wall apron flashing'),profiles,material,'SB_ROOF_BARGE_CAPPING')
      end
    end

    def clipped_abutment_runs(model, parameters, run)
      a, b = run.values_at('a', 'b')
      dx, dy = b[0] - a[0], b[1] - a[1]
      length = Math.hypot(dx, dy)
      raise 'Abutment flashing edge has no length' if length < 0.01
      ux, uy = dx / length, dy / length
      intervals = []
      model.entities.grep(Sketchup::Group).each do |wall|
        next unless wall.get_attribute('solid_building_group_build', 'kind') == 'wall'
        wall_parameters = JSON.parse(wall.get_attribute('solid_building_group_build', 'wall_parameters_json', '{}'))
        face_tolerance = wall_parameters.fetch('external_finish_mm', 0).to_f + 2.0
        SegmentWalls.path(wall, :outer).each_cons(2) do |first, last|
          points = [first, last].map { |point| [point.x.to_mm, point.y.to_mm] }
          next unless points.all? { |x, y| ((x-a[0])*uy-(y-a[1])*ux).abs <= face_tolerance }
          projected = points.map { |x, y| (x-a[0])*ux+(y-a[1])*uy }.sort
          if Generators.wall_points(wall).length == 2 && (ux.abs < 0.000001 || uy.abs < 0.000001)
            projected = [wall.bounds.min, wall.bounds.max].map { |point| (point.x.to_mm-a[0])*ux+(point.y.to_mm-a[1])*uy }.sort
          end
          lo, hi = [projected[0], 0.0].max, [projected[1], length].min
          next unless hi-lo > 0.01
          middle = [(a[0]+ux*(lo+hi)/2), (a[1]+uy*(lo+hi)/2)]
          z = parameters['roof_reference_z_mm'] + Math.tan(parameters['pitch'].degrees)*parameters['slope_sign']*(middle[parameters['slope_axis']]-parameters['roof_reference_coordinate_mm'])
          next unless wall.bounds.min.z.to_mm <= z && wall.bounds.max.z.to_mm >= z
          intervals << [lo, hi]
        end
      end
      merged = []
      intervals.sort.each do |lo, hi|
        if merged.any? && lo <= merged.last[1]+0.01
          merged.last[1] = [merged.last[1], hi].max
        else
          merged << [lo, hi]
        end
      end
      # The abutment can be marked before its receiving wall or step infill exists.
      # An empty result defers flashing until a rebuild finds wall contact.
      merged.map { |lo, hi| run.merge('a'=>[a[0]+ux*lo,a[1]+uy*lo], 'b'=>[a[0]+ux*hi,a[1]+uy*hi]) }
    end
  end
end
