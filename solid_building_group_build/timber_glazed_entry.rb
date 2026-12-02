# frozen_string_literal: true

module SolidBuildingGroupBuild
  # Generic elevation-style timber entry. No existing families are changed.
  module TimberGlazedEntry
    TYPE = 'timber_glazed_entry'
    FAMILY = { label: 'Timber glazed entry', class: 'External Doors', operation: 'hinged', leaves: 1,
               hardware: 'External entry set — lever + deadlock' }.freeze
    STYLES = {'basic'=>'Basic / existing', 'full_glass'=>'Style 1 - Timber surround and glass',
              'slim_glass'=>'Style 2 - Slim vertical glass', 'linear_timber'=>'Style 3 - Linear timber'}.freeze

    LEAF_STYLES = {'solid_timber'=>'Solid timber','timber_glazed'=>'Timber surround and glass','aluminium_glazed'=>'Aluminium and glass'}.freeze
    PANEL_DEFAULTS = {'leaf_panel_rows'=>1,'leaf_panel_columns'=>1,'leaf_left_stile_mm'=>90,
      'leaf_right_stile_mm'=>90,'leaf_top_rail_mm'=>90,'leaf_bottom_rail_mm'=>180,'leaf_mullion_mm'=>45}.freeze

    def self.validate_style(spec)
      return unless %w[external_hinged timber_glazed_entry].include?(spec['door_type']) && LEAF_STYLES.key?(spec['door_style'])
      %w[leaf_panel_rows leaf_panel_columns].each do |key|
        value=Float(spec.fetch(key,PANEL_DEFAULTS[key]))
        raise ArgumentError,'Panel rows and columns must be whole numbers from 1 to 12.' unless value.finite? && value==value.to_i && value.between?(1,12)
        spec[key]=value.to_i
      end
      PANEL_DEFAULTS.keys.grep(/_mm$/).each do |key|
        value=Float(spec.fetch(key,PANEL_DEFAULTS[key]))
        raise ArgumentError,'Door rails and stiles must be positive dimensions.' unless value.finite? && value>0
        spec[key]=value
      end
    end

    def self.panel_layout(spec,width,height)
      validate_style(spec)
      rows=spec.fetch('leaf_panel_rows',1).to_i;columns=spec.fetch('leaf_panel_columns',1).to_i
      left,right,top,bottom,bar=%w[leaf_left_stile_mm leaf_right_stile_mm leaf_top_rail_mm leaf_bottom_rail_mm leaf_mullion_mm].map { |key|Float(spec.fetch(key,PANEL_DEFAULTS[key])) }
      pane_width=(width-left-right-(columns-1)*bar)/columns
      pane_height=(height-top-bottom-(rows-1)*bar)/rows
      raise ArgumentError,'The selected rails or panel count leave no usable door panels.' unless pane_width>10 && pane_height>10
      frames=[[0,0,left,height],[width-right,0,width,height],[left,0,width-right,bottom],[left,height-top,width-right,height]]
      (columns-1).times { |i| x=left+(i+1)*pane_width+i*bar;frames<<[x,bottom,x+bar,height-top] }
      (rows-1).times do |j|
        z=bottom+(j+1)*pane_height+j*bar
        columns.times { |i|x=left+i*(pane_width+bar);frames<<[x,z,x+pane_width,z+bar] }
      end
      panes=rows.times.flat_map { |j|columns.times.map { |i|x=left+i*(pane_width+bar);z=bottom+j*(pane_height+bar);[x,z,x+pane_width,z+pane_height] } }
      {frames:frames,panes:panes}
    end

    def add_door_hardware(door, model, opening, *args)
      style = opening.fetch('door_style', opening['door_type'] == TYPE ? 'full_glass' : 'basic')
      if %w[external_hinged timber_glazed_entry].include?(opening['door_type']) && %w[full_glass slim_glass linear_timber].include?(style)
        opening = opening.merge('hardware_set'=>'Modern entry pull and deadlock')
      end
      super(door, model, opening, *args)
    end

    def add_door_leaf_assembly(door, model, opening, origin, direction, outward, leaf_depth, sill, length, height, frame_width, material)
      return super unless %w[external_hinged timber_glazed_entry].include?(opening['door_type'])
      style = opening.fetch('door_style', opening['door_type'] == TYPE ? 'full_glass' : 'basic')
      if LEAF_STYLES.key?(style)
        return super if style=='solid_timber' && opening.fetch('leaf_panel_rows',1).to_i==1 && opening.fetch('leaf_panel_columns',1).to_i==1
        layout=TimberGlazedEntry.panel_layout(opening,(length-2*frame_width).to_mm,(height-2*frame_width).to_mm)
        leaf=door.entities.add_group;leaf.name="SB Door leaf - #{LEAF_STYLES[style]}"
        leaf.layer=model.layers['SB_DOOR_LEAVES'] || model.layers.add('SB_DOOR_LEAVES')
        leaf.set_attribute(Generators::DICTIONARY,'role','door_leaf');leaf.set_attribute(Generators::DICTIONARY,'operation','hinged')
        panel=leaf.entities.add_group;panel.name='SB Door panel 1';panel.set_attribute(Generators::DICTIONARY,'role','door_panel')
        surface=style=='aluminium_glazed' ? OpeningColours.frame(model,opening) : material
        a=origin.offset(direction,frame_width);z=sill+frame_width
        layout[:frames].each { |x0,z0,x1,z1|add_rect_prism(panel.entities,a.offset(direction,x0.mm),a.offset(direction,x1.mm),leaf_depth,z+z0.mm,z+z1.mm,surface) }
        glass=style!='solid_timber'
        infill=glass ? Catalogue.window_glass_material(model,opening.fetch('leaf_glass_type','Clear Float')) : material
        inset=glass ? [leaf_depth.length/2-3.mm,0].max : 3.mm
        thickness=glass ? 6.mm : [leaf_depth.length-6.mm,1.mm].max
        layout[:panes].each_with_index do |(x0,z0,x1,z1),index|
          pane=panel.entities.add_group;pane.name="SB Door #{glass ? 'glass' : 'timber'} panel #{index+1}"
          pane.set_attribute(Generators::DICTIONARY,'role',glass ? 'door_leaf_glass' : 'door_leaf_infill')
          start=a.offset(outward,inset)
          add_rect_prism(pane.entities,start.offset(direction,x0.mm),start.offset(direction,x1.mm),vector_scale(outward,thickness),z+z0.mm,z+z1.mm,infill)
        end
        return leaf
      end
      return super if style == 'basic'
      raise ArgumentError, 'Unknown entrance door style.' unless STYLES.key?(style)

      width = length - 2 * frame_width
      leaf_height = height - 2 * frame_width
      stile = 90.mm
      top_rail = 90.mm
      bottom_rail = 180.mm
      raise ArgumentError, 'Timber glazed entry is too small for its glass panel.' if width <= 2 * stile || leaf_height <= top_rail + bottom_rail

      leaf = door.entities.add_group
      leaf.name = 'SB Door leaf — timber glazed entry'
      leaf.layer = model.layers['SB_DOOR_LEAVES'] || model.layers.add('SB_DOOR_LEAVES')
      leaf.set_attribute(Generators::DICTIONARY, 'role', 'door_leaf')
      leaf.set_attribute(Generators::DICTIONARY, 'operation', 'hinged')
      panel = leaf.entities.add_group
      panel.name = 'SB Timber entry panel with glass'
      panel.set_attribute(Generators::DICTIONARY, 'role', 'door_panel')
      a = origin.offset(direction, frame_width)
      z = sill + frame_width
      if style == 'linear_timber'
        add_rect_prism(panel.entities,a,a.offset(direction,width),leaf_depth,z,z+leaf_height,material)
        # Actual shallow surface lines, not additional coloured materials.
        [0,1].each do |side|
          face_origin = side == 0 ? a : a.offset(leaf_depth)
          1.upto(5) do |i|
            p = face_origin.offset(Z_AXIS,z+leaf_height*i/6.0)
            panel.entities.add_line(p,p.offset(direction,width))
          end
        end
        return leaf
      end
      glass_left = style == 'slim_glass' ? width*0.25 : stile
      glass_right = style == 'slim_glass' ? width*0.45 : width-stile
      [[0, glass_left, 0, leaf_height], [glass_right, width, 0, leaf_height],
       [glass_left, glass_right, 0, bottom_rail], [glass_left, glass_right, leaf_height-top_rail, leaf_height]].each do |x0,x1,z0,z1|
        add_rect_prism(panel.entities, a.offset(direction,x0), a.offset(direction,x1), leaf_depth, z+z0, z+z1, material)
      end
      glass = Catalogue.window_glass_material(model, opening.fetch('glass_type', 'Clear Float'))
      glass_origin = a.offset(vector_scale(leaf_depth, 0.5))
      add_rect_prism(panel.entities, glass_origin.offset(direction,glass_left), glass_origin.offset(direction,glass_right),
                     vector_scale(outward,6.mm), z+bottom_rail, z+leaf_height-top_rail, glass)
      leaf
    end
  end

  catalogue = Catalogue::DOOR_FAMILY_LIBRARY.merge(TimberGlazedEntry::TYPE => TimberGlazedEntry::FAMILY).freeze
  Catalogue.send(:remove_const, :DOOR_FAMILY_LIBRARY)
  Catalogue.const_set(:DOOR_FAMILY_LIBRARY, catalogue)
  hardware = Catalogue::DOOR_HARDWARE_SETS.merge('Modern entry pull and deadlock'=>{handle:'pull',deadlock:true,privacy:false,weather_seal:true,hinges:3,door_stop:true}).freeze
  Catalogue.send(:remove_const,:DOOR_HARDWARE_SETS)
  Catalogue.const_set(:DOOR_HARDWARE_SETS,hardware)
  Generators.prepend(TimberGlazedEntry) unless Generators.ancestors.include?(TimberGlazedEntry)
end
