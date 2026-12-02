# frozen_string_literal: true
module SolidBuildingGroupBuild
  module ProjectOrientation
    extend self
    D='solid_building_group_build'
    POLICY='building_axes_with_separate_true_north'
    def survey_transform(model=Sketchup.active_model)
      data=JSON.parse(model.get_attribute(D,'project_orientation_json','{}'))
      Geom::Transformation.new(data.fetch('survey_to_model',Geom::Transformation.new.to_a))
    end
    def survey_to_model(point,model=Sketchup.active_model)
      point.transform(survey_transform(model))
    end
    def model_to_survey(point,model=Sketchup.active_model)
      point.transform(survey_transform(model).inverse)
    end
    def apply(model,degrees)
      raise 'Exit component editing first.' if model.active_path
      raise 'Update scenes separately before changing project orientation.' unless model.pages.length==0
      raise 'Enter a finite rotation.' unless degrees.to_f.finite?
      entities=model.entities.to_a
      raise 'Unlock the project objects first.' if entities.any?{|e|e.respond_to?(:locked?) && e.locked?}
      rotation=Geom::Transformation.rotation(ORIGIN,Z_AXIS,degrees.to_f.degrees)
      old_north=model.shadow_info['NorthAngle'].to_f
      transform=rotation*survey_transform(model)
      model.start_operation('SBG align project to modelling axes',true)
      begin
        model.entities.transform_entities(rotation,entities)
        entities.grep(Sketchup::Group).each do |g|
          next unless g.get_attribute(D,'kind')=='wall'
          g.set_attribute(D,'container_transform_json',g.transformation.to_a.to_json)
          payload=JSON.parse(g.get_attribute(D,'junction_role_overrides_json','{}'))
          payload.each_value do |roles|
            roles.each_value do |xy|
              p=Geom::Point3d.new(xy[0].mm,xy[1].mm,0).transform(rotation)
              xy[0]=p.x.to_mm;xy[1]=p.y.to_mm
            end
          end
          g.set_attribute(D,'junction_role_overrides_json',payload.to_json)
        end
        north=(old_north-degrees.to_f)%360
        model.shadow_info['NorthAngle']=north
        model.axes.set(ORIGIN,X_AXIS,Y_AXIS,Z_AXIS)
        model.set_attribute(D,'project_orientation_json',{
          policy:POLICY,survey_to_model:transform.to_a,model_to_survey:transform.inverse.to_a,
          north_angle:north,source_survey_coordinates_preserved:true
        }.to_json)
        datum=JSON.parse(model.get_attribute(D,'project_datum_json','{}'))
        datum['north_model_axis']='Separate NorthAngle; not necessarily +Y'
        datum['north_angle_degrees']=north
        model.set_attribute(D,'project_datum_json',datum.to_json)
        model.commit_operation
        {rotation_degrees:degrees,true_north_degrees:north,objects:entities.length}
      rescue
        model.abort_operation
        raise
      end
    end
    def align_selected
      wall=Sketchup.active_model.selection.grep(Sketchup::Group).find{|g|g.get_attribute(D,'kind')=='wall'}
      raise 'Select a building wall to establish the project direction.' unless wall
      points=Generators.wall_points(wall);v=points[1]-points[0]
      heading=Math.atan2(v.y,v.x)*180/Math::PI
      rotation=(heading/90.0).round*90.0-heading
      return UI.messagebox('The selected wall already follows the modelling axes.') if rotation.abs<0.001
      return unless UI.messagebox('Rotate the entire model and site to align this wall with red/green, retaining true north? Save a backup first.',MB_YESNO)==IDYES
      apply(Sketchup.active_model,rotation)
      Sketchup.active_model.active_view.zoom_extents
    rescue StandardError=>e
      UI.messagebox(e.message)
    end
    def install_defaults
      Sketchup.write_default('SolidBuildingGroupBuild','project_coordinate_convention',POLICY)
    end
  end
end
