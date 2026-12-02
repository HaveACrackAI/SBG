# frozen_string_literal: true
require 'json'
require 'open3'
require 'tmpdir'
require 'tempfile'
module SolidBuildingGroupBuild
  # Paint is wall-owned; never recolour the shared source cladding material.
  module CladdingColour
    extend self
    def validate(value)
      return nil if value.to_s.empty?
      raise ArgumentError, 'Choose a valid cladding colour.' unless value.is_a?(String) && value.match?(/\A#[0-9a-f]{6}\z/i)
      value.downcase
    end

    def material(model, parameters, source)
      return source unless parameters['profile_name']=='Cladding - NSW'
      hex=validate(parameters['cladding_colour_hex'])
      return source unless hex
      texture_path=source.texture && paint_texture(source.texture.filename,hex)
      name="#{source.name} — #{hex} [cladding paint relief-v1]"
      painted=model.materials[name] || model.materials.add(name)
      rgb=hex.delete_prefix('#').scan(/../).map{|part|part.to_i(16)}
      same_texture=if source.texture && painted.texture
        painted.texture.filename==texture_path && painted.texture.width==source.texture.width && painted.texture.height==source.texture.height
      else
        source.texture.nil? && painted.texture.nil?
      end
      colour_matches=source.texture ? !colourized?(painted) : painted.color && painted.color.to_a.first(3)==rgb
      if same_texture && painted.alpha==source.alpha && colour_matches &&
          painted.get_attribute('solid_building_group_build','library_material_id')==parameters['external_finish_material_id'] &&
          painted.get_attribute('solid_building_group_build','cladding_colour_hex')==hex
        return painted
      end
      if source.texture
        painted.texture=texture_path unless painted.texture && painted.texture.filename==texture_path
        if painted.texture.width!=source.texture.width || painted.texture.height!=source.texture.height
          painted.texture.size=[source.texture.width,source.texture.height]
        end
      else
        painted.texture=nil if painted.texture
      end
      painted.alpha=source.alpha unless painted.alpha==source.alpha
      if source.texture
        painted.color=nil if colourized?(painted)
      else
        painted.color=Sketchup::Color.new(*rgb) unless painted.color && painted.color.to_a.first(3)==rgb
      end
      painted.set_attribute('solid_building_group_build','library_material_id',parameters['external_finish_material_id'])
      painted.set_attribute('solid_building_group_build','cladding_colour_hex',hex)
      painted
    end

    def colourized?(material)
      material.respond_to?(:materialType) && material.materialType==Sketchup::Material::MATERIAL_COLORIZED_TEXTURED
    end

    def paint_texture(source,hex)
      raise ArgumentError,'The original cladding texture is unavailable.' unless File.file?(source)
      stamp=[source,File.size(source),File.mtime(source).to_f,hex]
      @paint_textures ||= {}
      cached=@paint_textures[stamp]
      return cached if cached && File.file?(cached)
      python=DrawingPacket.send(:find_python)
      raise 'The SBG Python runtime is unavailable.' unless python
      Tempfile.create(['sbg-cladding-paint','.json']) do |reply|
        reply.close
        request={source:source,colour:hex,cache:File.join(Dir.tmpdir,'sbg-cladding-paint-relief-v1')}
        _out,_err,status=Open3.capture3(python,'-X','utf8',File.join(__dir__,'backend','cladding_paint_texture.py'),'--response-file',reply.path,stdin_data:JSON.generate(request))
        result=JSON.parse(File.read(reply.path))
        raise(result['error'] || 'Cladding paint texture could not be prepared.') unless status.success? && result['ok'] && File.file?(result['path'].to_s)
        @paint_textures[stamp]=result['path']
      end
    end

    # A paint-only edit must not rebuild wall geometry or resolve junctions.
    def paint_wall(model,wall,paint)
      roof_step = wall.get_attribute('solid_building_group_build','roof_step_key')
      old = roof_step ? SegmentWalls.parameters(wall, 0) : Generators.wall_parameters(wall)
      return false unless old['profile_name']=='Cladding - NSW'
      return false if wall.get_attribute('solid_building_group_build','footing_infill_json') ||
        (wall.get_attribute('solid_building_group_build','roof_infill_json') && !roof_step)
      fresh=old.merge(paint)
      validate(fresh['cladding_colour_hex'])
      records=SegmentWalls.records(wall)
      if records.empty?
        layers=wall.entities.grep(Sketchup::Group).select{|group|group.layer.name=='SB_WALL_EXTERNAL_FINISH'}
        layers.select! { |group| group.name == 'Infill external finish' } if roof_step
        return false unless layers.length==1
        source=Catalogue.library_material(model,fresh['external_finish_material_id'],fresh['external_finish_material_name'],[190,144,112])
        paint_entities(layers.first.entities,material(model,fresh,source))
        layers.first.set_attribute('solid_building_group_build','cladding_finish',fresh['cladding_finish'])
        layers.first.set_attribute('solid_building_group_build','cladding_colour_hex',fresh['cladding_colour_hex'].to_s)
      else
        updates=records.to_h{|index,parameters|[Integer(index),parameters.merge(paint)]}
        return false unless paint_segments(model,wall,updates)
      end
      Generators.store_wall_parameters(wall,fresh)
      true
    end

    def paint_segments(model,wall,updates)
      roof_step = wall.get_attribute('solid_building_group_build','roof_step_key')
      return false if wall.get_attribute('solid_building_group_build','footing_infill_json') ||
        (wall.get_attribute('solid_building_group_build','roof_infill_json') && !roof_step)
      plans=[]
      updates.each do |index,fresh|
        old=SegmentWalls.parameters(wall,index)
        return false unless old['profile_name']=='Cladding - NSW' && fresh['profile_name']==old['profile_name']
        changed=(old.keys|fresh.keys).select{|key|old[key]!=fresh[key]}
        return false unless (changed-%w[cladding_colour_hex cladding_finish]).empty?
        layers=wall.entities.grep(Sketchup::Group).select do |group|
          next false unless group.layer.name == 'SB_WALL_EXTERNAL_FINISH'
          roof_step ? index.zero? && group.name == 'Infill external finish' :
            group.get_attribute('solid_building_group_build','wall_segment_index') == index
        end
        return false unless layers.length==1
        validate(fresh['cladding_colour_hex'])
        plans << [index,fresh,layers.first]
      end
      return false if plans.empty?
      records=SegmentWalls.records(wall)
      finishes={}
      plans.each do |index,parameters,layer|
        key=parameters.values_at('external_finish_material_id','cladding_colour_hex')
        finish=finishes[key] ||= begin
          source=Catalogue.library_material(model,parameters['external_finish_material_id'],parameters['external_finish_material_name'],[190,144,112])
          material(model,parameters,source)
        end
        paint_entities(layer.entities,finish)
        layer.set_attribute('solid_building_group_build','cladding_finish',parameters['cladding_colour_hex'].to_s.empty? ? 'Original' : 'Painted')
        layer.set_attribute('solid_building_group_build','cladding_colour_hex',parameters['cladding_colour_hex'].to_s)
        records[index.to_s]=parameters
      end
      wall.set_attribute('solid_building_group_build','segment_parameters_json',JSON.generate(records))
      true
    end

    def paint_entities(entities,finish)
      entities.each do |entity|
        if entity.is_a?(Sketchup::Face)
          entity.material=finish;entity.back_material=finish
        elsif entity.is_a?(Sketchup::Group)
          paint_entities(entity.entities,finish)
        end
      end
    end
  end
end
