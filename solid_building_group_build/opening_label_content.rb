# frozen_string_literal: true
require_relative 'catalogue'
require_relative 'measurement_units'
module SolidBuildingGroupBuild
  module OpeningLabelContent
    extend self
    def number(value)
      n=Float(value);raise 'Missing or invalid opening dimension' unless n>0
      return MeasurementUnits.format_length_mm(n) if MeasurementUnits.imperial?
      n==n.round ? n.round.to_s : n.round(1).to_s
    end
    def details(s)
      size="#{number(s['height_mm'])}H x #{number(s['width_mm'])}W"
      if s['kind']=='window'
        type=s.fetch('window_type')
        name=Catalogue::WINDOW_FAMILIES.fetch(type).fetch(:label)
        code=type=='awning' ? 'AW' : (type=='sliding' && s['frame_type']=='aluminium' ? 'ASW' : name.upcase)
        "#{code} #{size}"
      else
        type=s.fetch('door_type')
        name=Catalogue::DOOR_FAMILY_LIBRARY.fetch(type).fetch(:label)
        case type
        when 'internal_hinged', 'external_hinged' then number(s['leaf_width_mm'] || s.fetch('width_mm'))
        when 'timber_glazed_entry' then number(s['leaf_width_mm'] || s.fetch('width_mm'))
        when 'cavity' then "#{number(s.fetch('leaf_width_mm'))} CSD"
        when 'square_set' then "#{size} SQ SET"
        when 'panel_lift' then "PANEL LIFT #{size}"
        when 'sliding' then "SLIDING #{size}"
        when 'stacker_sliding' then "STACKER #{size}"
        else "#{name.upcase} #{size}"
        end
      end
    end
    def apply(group,spec)
      value=details(spec)
      if group.get_attribute('SBG_Approved_Labels','approved')
        expected=group.get_attribute('SBG_Approved_Labels','approved_content')
        raise "Approved label content changed for #{spec['label']}; review before rebuilding" unless expected==value
        return
      end
      return if group.get_attribute('SBG_Opening_Plan_Label','details')==value && group.entities.grep(Sketchup::Group).any?{|e|e.name=='SBG opening type and size'}
      group.entities.grep(Sketchup::Group).select{|e|e.name=='SBG opening type and size'}.each(&:erase!)
      base=group.definition.bounds
      line=group.entities.add_group;line.name='SBG opening type and size'
      line.entities.add_3d_text(value,TextAlignCenter,'Arial Narrow',false,false,162.mm,0.1.mm,0,true,0)
      b=line.definition.bounds
      ratio=base.height/b.height
      line.entities.transform_entities(Geom::Transformation.scaling(ratio),line.entities.to_a)
      b=line.definition.bounds
      line.transform!(Geom::Transformation.translation([base.center.x-b.center.x,base.min.y-base.height*0.35-b.max.y,base.min.z-b.min.z]))
      ink=Sketchup.active_model.materials['SBG Plan Label Red']
      line.entities.grep(Sketchup::Face).each{|e|e.material=ink;e.back_material=ink}
      line.entities.grep(Sketchup::Edge).each{|e|e.material=ink}
      group.set_attribute('SBG_Opening_Plan_Label','details',value)
      group.set_attribute('SBG_Opening_Plan_Label','size_basis',%w[internal_hinged external_hinged cavity].include?(spec['door_type']) ? 'leaf width mm' : 'model opening height x width mm')
    end
  end
end
