# frozen_string_literal: true
module SolidBuildingGroupBuild
  module ArchitecturalPlanAnnotations
    extend self
    D = 'solid_building_group_build'

    def boundary_foot(point, first, last)
      vector=last-first
      return if vector.length<1.mm
      fraction=(point-first).dot(vector)/vector.dot(vector)
      first.offset(vector,vector.length*fraction) if fraction.between?(0,1)
    end
    def site_offsets(document, page, viewport, model)
      boundary = model.entities.grep(Sketchup::Group).find { |group| group.get_attribute(D, 'site_role') == 'boundary' }
      return 0 unless boundary
      edges = boundary.entities.grep(Sketchup::Edge).map { |edge| [edge.start.position,edge.end.position].map { |point| q=point.transform(boundary.transformation); Geom::Point3d.new(q.x,q.y,0) } }
      walls = model.entities.grep(Sketchup::Group).select { |group| group.get_attribute(D,'kind')=='wall' && group.get_attribute(D,'centreline_mm') && Generators.wall_parameters(group)['classification']=='external' }
      points = walls.flat_map { |wall| SegmentWalls.path(wall,:outer).map { |point| [Geom::Point3d.new(point.x,point.y,0),wall.persistent_id] } }
      return 0 if points.empty?
      centre = Geom::Point3d.new(points.sum { |point,_| point.x }/points.length, points.sum { |point,_| point.y }/points.length,0)
      count = 0
      front_scene=model.pages.find { |scene| scene.get_attribute(D,'scene_key')=='elevation_Front' }
      return 0 unless front_scene
      direction=front_scene.camera.direction
      front=Geom::Vector3d.new(direction.x,direction.y,0)
      return 0 if front.length<0.001
      front.normalize!
      left=front.cross(Z_AXIS)
      {front: front, rear: front.reverse, left: left, right: left.reverse}.each do |side,inward|
        candidates = edges.flat_map do |a,b|
          vector=b-a; next [] if vector.length<1.mm
          normal=Geom::Vector3d.new(-vector.y,vector.x,0).normalize
          normal.reverse! if (centre-a).dot(normal)<0
          next [] if normal.dot(inward)<0.7
          points.filter_map do |point,pid|
            foot=boundary_foot(point,a,b)
            next unless foot
            distance=(point-foot).dot(normal)
            next unless distance>1.mm
            [distance,foot,point,pid]
          end
        end
        next if candidates.empty?
        distance,foot,point,pid=candidates.min_by(&:first)
        first=viewport.model_to_paper_point(foot); last=viewport.model_to_paper_point(point)
        dimension=Layout::LinearDimension.new(first,last,5.0/25.4,Layout::LinearDimension::DIMENSION_LINE_ALIGNED)
        document.add_entity(dimension,document.layers.find { |layer| layer.name=='SBG Dimensions and Levels' },page)
        dimension.connect(Layout::ConnectionPoint.new(viewport,foot,boundary.persistent_id.to_s),Layout::ConnectionPoint.new(viewport,point,pid.to_s))
        dimension.auto_scale=true
        dimension.style=AnnotationStandard.dimension_style
        dimension.set_attribute('SBG','dimension_basis','Boundary to house - '+side.to_s)
        dimension.set_attribute('SBG','setback_mm',distance.to_mm)
        count+=1
      end
      count
    end
  end
end
