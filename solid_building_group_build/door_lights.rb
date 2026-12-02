# frozen_string_literal: true
module SolidBuildingGroupBuild
  module DoorLights
    extend self
    TYPES=%w[external_hinged external_hinged_double external_glass_hinged french pivot].freeze
    def dimensions(spec,width,height,frame)
      return [0,0,0] unless TYPES.include?(spec['door_type'])
      side=spec.fetch('sidelights','none')
      raise ArgumentError,'Invalid sidelight selection.' unless %w[none left right both].include?(side)
      left=%w[left both].include?(side) ? Float(spec.fetch('left_sidelight_mm',300)).mm : 0
      right=%w[right both].include?(side) ? Float(spec.fetch('right_sidelight_mm',300)).mm : 0
      top=spec.fetch('include_highlight',false) ? Float(spec.fetch('highlight_height_mm',300)).mm : 0
      raise ArgumentError,'Light dimensions must be finite and positive when enabled.' unless [left,right,top].all?{|v|v.to_f.finite? && v>=0 && (v==0 || v>frame)}
      raise ArgumentError,'Sidelights leave insufficient room for the door.' unless width-left-right > 2*frame+300.mm
      raise ArgumentError,'Highlight leaves insufficient door height.' unless height-top > 2*frame+600.mm
      [left,right,top]
    end
    def build(door,model,spec,origin,across,depth,sill,width,height,frame,material)
      left,right,top=dimensions(spec,width,height,frame)
      return [left,right,top] if [left,right,top].all?(&:zero?)
      group=door.entities.add_group
      group.name='SB Door sidelights and highlight'
      group.layer=model.layers['SB_DOOR_LIGHTS'] || model.layers.add('SB_DOOR_LIGHTS')
      group.set_attribute(Generators::DICTIONARY,'role','door_lights')
      glass=Catalogue.window_glass_material(model,spec.fetch('light_glass_type','Clear Float'))
      g=Generators
      door_height=height-top
      [[left,left+frame,left>0],[width-right-frame,width-right,right>0]].each do |a,b,enabled|
        g.add_rect_prism(group.entities,origin.offset(across,a),origin.offset(across,b),depth,sill,sill+door_height,material) if enabled
      end
      g.add_rect_prism(group.entities,origin.offset(across,frame),origin.offset(across,width-frame),depth,sill+door_height-frame,sill+door_height,material) if top>0
      rectangles=[]
      rectangles<<[frame,left,frame,door_height-frame] if left>0
      rectangles<<[width-right,width-frame,frame,door_height-frame] if right>0
      rectangles<<[frame,width-frame,door_height,height-frame] if top>0
      rectangles.each_with_index do |(a,b,bottom,upper),i|
        pane=group.entities.add_group;pane.name="SB Door fixed glass #{i+1}";pane.layer=group.layer
        p=origin.offset(across,a)+g.vector_scale(depth,0.5);q=origin.offset(across,b)+g.vector_scale(depth,0.5)
        g.face_with_material(pane.entities,[p.offset(Z_AXIS,sill+bottom),q.offset(Z_AXIS,sill+bottom),q.offset(Z_AXIS,sill+upper),p.offset(Z_AXIS,sill+upper)],glass)
        g.add_rect_prism(group.entities,origin.offset(across,a),origin.offset(across,b),depth,sill,sill+frame,material) if bottom==frame
      end
      [left,right,top]
    end
  end
end
