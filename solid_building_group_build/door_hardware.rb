# frozen_string_literal: true
require 'json'
require 'digest'
module SolidBuildingGroupBuild
  module DoorHardware
    extend self
    KIND='door_hardware_component'

    def asset_path(part)
      root=File.expand_path(ProjectLibrary.store_root)
      path=File.expand_path(part.fetch('file'),root)
      raise ArgumentError,'Hardware component points outside the library.' unless path.start_with?(root+File::SEPARATOR) && File.extname(path).downcase=='.skp'
      raise ArgumentError,'The selected hardware component is missing.' unless File.file?(path)
      raise ArgumentError,'Hardware component changed; verify it before use.' unless Digest::SHA256.file(path).hexdigest==part.fetch('sha256')
      path
    end

    def catalogue
      JSON.parse(File.read(File.join(__dir__,'door_hardware_catalogue.json'))).select do |record|
        record.fetch('parts').all? { |part|asset_path(part) }
      rescue ArgumentError,KeyError
        false
      end
    end

    def record(id)
      ProjectLibrary.material_records.find { |row|row['id']==id && row['asset_kind']==KIND }
    end

    def validate(spec)
      mode=spec.fetch('hardware_mode','Legacy')
      raise ArgumentError,'Choose library hardware or None.' unless %w[Legacy None Library].include?(mode)
      return spec unless mode=='Library'
      selected=record(spec['hardware_product_id'])
      raise ArgumentError,'Choose an available hardware component.' unless selected
      raise ArgumentError,'This hardware does not fit the selected door type.' unless Array(selected['allowed_door_types']).include?(spec['door_type'])
      raise ArgumentError,'Choose a handle in the main hardware selector.' unless selected.fetch('hardware_role','handle')=='handle'
      selected.fetch('parts').each { |part|asset_path(part) }
      spec['hardware_product_name']=selected['name']
      spec['hardware_function']=selected['function']
      spec['hardware_stop_mount']='door' unless spec['hardware_stop_product_id'].to_s.empty?
      %w[privacy stop].each do |role|
        next if spec["hardware_#{role}_product_id"].to_s.empty?
        accessory=record(spec["hardware_#{role}_product_id"])
        raise ArgumentError,"Choose a compatible #{role} component." unless accessory && accessory['hardware_role']==role && Array(accessory['allowed_door_types']).include?(spec['door_type'])
        accessory.fetch('parts').each { |part|asset_path(part) }
        spec["hardware_#{role}_product_name"]=accessory['name']
        spec['hardware_function']='Privacy' if role=='privacy'
      end
      spec
    end

    def choose(dialog,context)
      type=context.fetch('door_type')
      role=context.fetch('role','handle')
      raise ArgumentError,'Unknown hardware component.' unless %w[handle privacy stop].include?(role)
      raise ArgumentError,'Unknown door type.' unless Catalogue::DOOR_FAMILY_LIBRARY.key?(type)
      available=ProjectLibrary.material_records.any? { |r|r['asset_kind']==KIND && r.fetch('hardware_role','handle')==role && Array(r['allowed_door_types']).include?(type) }
      raise ArgumentError,'No verified component is available for this door type yet. Choose None while that selection is prepared.' unless available
      target=role=='handle' ? 'door.hardware.'+type : 'door.hardware.'+role+'.'+type
      ProjectLibrary.show(target:target,category:'Hardware') do |selected|
        raise ArgumentError,'This component does not fit the selected door.' unless selected.fetch('hardware_role','handle')==role && Array(selected['allowed_door_types']).include?(type)
        selected.fetch('parts').each { |part|asset_path(part) }
        slot=role=='handle' ? 'hardware' : 'hardware_'+role
        dialog.execute_script("receiveDoorComponent('#{slot}',#{ProjectLibrary.javascript(selected.slice('id','name'))})") if dialog.visible?
      end
    end

    def placement(part,side,origin,across,inside,sill,length,frame_width,leaf_thickness,right_hinge,spec={})
      setback=part.fetch('edge_setback_mm').to_f.mm
      if part['mount_rule']=='latch_stile'
        style=spec.fetch('door_style','solid_timber')
        glazed=%w[timber_glazed aluminium_glazed].include?(style)
        stile=spec.fetch(right_hinge ? 'leaf_left_stile_mm' : 'leaf_right_stile_mm',90).to_f
        setback=(glazed ? stile/2.0 : 80).mm
      end
      if part['mount']=='floor'
        x=right_hinge ? frame_width+setback : length-frame_width-setback
        point=origin.offset(across,x).offset(Z_AXIS,sill+frame_width+50.mm)
        outside=spec.fetch('swing_position','inside_left').start_with?('outside_')
        point=point.offset(inside.reverse,leaf_thickness) if outside
        return Geom::Transformation.axes(point,across,outside ? Z_AXIS : Z_AXIS.reverse,outside ? inside.reverse : inside)
      end
      x=right_hinge ? frame_width+setback : length-frame_width-setback
      point=origin.offset(across,x).offset(Z_AXIS,sill+part.fetch('mount_height_mm').to_f.mm)
      point=point.offset(inside.reverse,leaf_thickness) if side=='exterior'
      normal=side=='exterior' ? inside.normalize : inside.reverse.normalize
      anchor=Geom::Vector3d.new(*part.fetch('anchor_mm').map { |v| -Float(v).mm })
      axis=part['mirror_with_hinge'] && right_hinge ? across.reverse : across
      Geom::Transformation.axes(point,axis,normal,Z_AXIS)*Geom::Transformation.translation(anchor)
    end

    def build(door,model,spec,origin,across,inside,sill,length,_height,frame_width)
      mode=spec.fetch('hardware_mode','Legacy')
      return false if mode=='Legacy' || spec.fetch('operation','').start_with?('garage_')
      validate(spec)
      return true if mode=='None'
      selected=record(spec['hardware_product_id'])
      hardware=door.entities.add_group
      hardware.name='SB Door hardware — '+selected.fetch('name')
      hardware.layer=model.layers['SB_DOOR_HARDWARE'] || model.layers.add('SB_DOOR_HARDWARE')
      hardware.set_attribute(Generators::DICTIONARY,'role','door_hardware')
      hardware.set_attribute(Generators::DICTIONARY,'hardware_product_id',selected['id'])
      hardware.set_attribute(Generators::DICTIONARY,'hardware_function',spec['hardware_function'])
      components=[selected]
      components << record(spec['hardware_privacy_product_id']) unless spec['hardware_privacy_product_id'].to_s.empty?
      include_stop=![false,'false'].include?(spec.fetch('include_door_stop',true))
      components << record(spec['hardware_stop_product_id']) if include_stop && !spec['hardware_stop_product_id'].to_s.empty?
      components.each do |component|
       component.fetch('parts').each do |part|
        path=asset_path(part)
        definition=model.definitions.find { |d|d.get_attribute(Generators::DICTIONARY,'hardware_source_sha256')==part['sha256'] }
        unless definition
          definition=model.definitions.load(path)
          definition.set_attribute(Generators::DICTIONARY,'hardware_source_sha256',part['sha256'])
        end
        part.fetch('sides').each do |side|
          group=hardware.entities.add_group
          group.name="SB #{side} #{component['name']}"
          group.set_attribute(Generators::DICTIONARY,'role','hardware_component')
          group.set_attribute(Generators::DICTIONARY,'mount_side',side)
          group.set_attribute(Generators::DICTIONARY,'hardware_product_id',component['id'])
          group.set_attribute(Generators::DICTIONARY,'stop_mount',spec.fetch('hardware_stop_mount','door')) if component['hardware_role']=='stop'
          transform=placement(part,side,origin,across,inside,sill,length,frame_width,spec.fetch('leaf_thickness_mm',40).to_f.mm,spec.fetch('opening_direction','left')=='right',spec)
          group.entities.add_instance(definition,transform)
        end
      end
      end
      true
    end
  end
end
