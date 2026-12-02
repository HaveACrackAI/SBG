# frozen_string_literal: true

module SolidBuildingGroupBuild
  module WindowSashes
    extend self

    SUPPORTED = %w[fixed custom full_height_glazed_panel sliding sliding_double stacker
      stacker_double awning casement french single_hung double_hung bifold bifold_double
      hopper tilt_turn curtain louvre_glass louvre_metal].freeze

    # Each sash owns its glass and framing. Sliding/hung sashes occupy separate
    # tracks; there is no continuous glass sheet behind all the panels.
    def build(window, spec, origin, direction, depth, sill, width, height, frame_width, frame, glass)
      if %w[louvre_glass louvre_metal].include?(spec['window_type'])
        return build_louvres(window, spec, origin, direction, depth, sill, width, height, frame_width, frame, glass)
      end
      family = Catalogue::WINDOW_FAMILIES.fetch(spec.fetch('window_type'))
      operation = family.fetch(:operation)
      count = Integer(spec.fetch('panel_count', family.fetch(:panes)))
      raise ArgumentError, 'Choose between one and six panels.' unless count.between?(1,6)
      layout = spec.fetch('band_layout', 'single')
      if operation == 'sliding' && %w[fixed_above_sliding sliding_above_fixed sliding_above_sliding].include?(layout)
        return build_mixed_sliding(window, spec, origin, direction, depth, sill, width, height, frame_width, frame, glass)
      end
      band_count = operation == 'awning' ? (layout == 'triple_awning' ? 3 : (layout == 'single' ? 1 : 2)) : 1
      split = band_count > 1
      ratio = Float(spec.fetch('bottom_band_percent',50)) / 100
      raise ArgumentError, 'Bottom panel height must be between 20 and 80 percent.' if band_count == 2 && !ratio.between?(0.2,0.8)
      clear_width = width - 2 * frame_width
      clear_height = height - 2 * frame_width
      hung = operation == 'hung'
      overlap = %w[sliding hung].include?(operation) ? 20.mm : 0.mm
      panel_width = hung ? clear_width : (clear_width + (count - 1) * overlap) / count
      panel_height = hung ? (clear_height + overlap) / 2 : clear_height
      rail = operation == 'fixed' && count == 1 ? 0.mm : [30.mm, panel_width / 5, panel_height / 5].min
      normal = depth.normalize
      track_count = %w[sliding hung].include?(operation) ? count : 1
      track_depth = depth.length / track_count
      sash_depth = [30.mm, track_depth * 0.8].min
      (count * band_count).times do |cell|
        index = cell % count
        band_index = cell / count
        if split
          upper = band_index == band_count - 1
          operation = if layout == 'triple_awning'
                        'awning'
                      else
                        ((layout == 'fixed_above_awning' && upper) || (layout == 'awning_above_fixed' && !upper)) ? 'fixed' : 'awning'
                      end
          panel_height = band_count == 3 ? clear_height / 3.0 : (upper ? clear_height*(1-ratio) : clear_height*ratio)
        end
        x = frame_width + (hung ? 0 : index * (panel_width - overlap))
        z = sill + frame_width + (hung ? index * (panel_height - overlap) : 0)
        z += if band_count == 3
               band_index * panel_height
             elsif split && upper
               clear_height * ratio
             else
               0
             end
        track = track_count == 1 ? 0 : index
        front = origin.offset(direction, x).offset(normal, track * track_depth + (track_depth - sash_depth) / 2)
        sash = window.entities.add_group
        sash.name = "SB Window sash #{index + 1} — #{operation}"
        sash.layer = Sketchup.active_model.layers['SB_WINDOW_SASHES'] || Sketchup.active_model.layers.add('SB_WINDOW_SASHES')
        sash.set_attribute(Generators::DICTIONARY, 'role', 'window_sash')
        sash.set_attribute(Generators::DICTIONARY, 'sash_index', index)
        sash.set_attribute(Generators::DICTIONARY, 'operation', operation)
        band_name = band_count == 3 ? %w[lower middle upper][band_index] : (split && upper ? 'upper' : 'lower')
        sash.set_attribute(Generators::DICTIONARY, 'band', band_name)
        sash_vector = normal.clone
        sash_vector.length = sash_depth
        if rail > 0
          members = sash.entities.add_group
          members.name = 'SB Sash framing'
          members.layer = Sketchup.active_model.layers['SB_WINDOW_FRAMES']
          g = Generators
          g.add_rect_prism(members.entities, front, front.offset(direction, rail), sash_vector, z, z + panel_height, frame)
          g.add_rect_prism(members.entities, front.offset(direction, panel_width - rail), front.offset(direction, panel_width), sash_vector, z, z + panel_height, frame)
          g.add_rect_prism(members.entities, front.offset(direction, rail), front.offset(direction, panel_width - rail), sash_vector, z, z + rail, frame)
          g.add_rect_prism(members.entities, front.offset(direction, rail), front.offset(direction, panel_width - rail), sash_vector, z + panel_height - rail, z + panel_height, frame)
        end
        pane = sash.entities.add_group
        pane.name = "SB Glass pane #{index + 1}"
        pane.layer = Sketchup.active_model.layers['SB_WINDOW_GLASS']
        a = front.offset(direction, rail).offset(normal, sash_depth / 2)
        b = front.offset(direction, panel_width - rail).offset(normal, sash_depth / 2)
        Generators.face_with_material(pane.entities, [a.offset(Z_AXIS, z + rail), b.offset(Z_AXIS, z + rail), b.offset(Z_AXIS, z + panel_height - rail), a.offset(Z_AXIS, z + panel_height - rail)], glass)
        # Store motion independently of the current state so repeated opening
        # and closing cannot accumulate offsets.
        motion = nil
        if operation == 'sliding'
          modes = spec['panel_modes'].to_s.split(',').map(&:strip)
          if modes.empty?
            fixed_index = spec.fetch('opening_direction', 'left') == 'right' ? count - 1 : 0
            destination = fixed_index
          else
            raise ArgumentError, 'Set one fixed, left or right mode for each panel.' unless modes.length==count && modes.all?{|m| %w[fixed left right].include?(m)}
            destination = case modes[index]; when 'left' then index-1; when 'right' then index+1; else index; end
            raise ArgumentError, 'A sliding panel cannot slide beyond the frame.' unless destination.between?(0,count-1)
          end
          motion = Geom::Transformation.translation(direction.clone.tap { |v| v.length = (index - destination).abs * (panel_width - overlap); v.reverse! if index > destination }) unless index == destination
        elsif hung && (index.zero? || spec['window_type'] == 'double_hung')
          motion = Geom::Transformation.translation([0, 0, (index.zero? ? 1 : -1) * (panel_height - overlap)])
        elsif %w[awning hopper].include?(operation)
          pivot = front.offset(Z_AXIS, operation == 'awning' ? z + panel_height : z)
          # depth points into the building; the bottom of a top-hung sash
          # must travel in the opposite direction, towards the exterior.
          angle = direction.cross(Z_AXIS).dot(normal) > 0 ? 30.degrees : -30.degrees
          angle = -angle if operation == 'hopper'
          motion = Geom::Transformation.rotation(pivot, direction, angle)
        elsif operation == 'casement'
          right = count > 1 ? index == count - 1 : spec.fetch('opening_direction', 'left') == 'right'
          pivot = front.offset(direction, right ? panel_width : 0).offset(Z_AXIS, z)
          angle = direction.cross(normal).z > 0 ? -45.degrees : 45.degrees
          motion = Geom::Transformation.rotation(pivot, Z_AXIS, right ? -angle : angle)
        end
        sash.set_attribute(Generators::DICTIONARY, 'open_transform', motion.to_a) if motion
        add_sliding_marker(sash,front,direction,normal,z,panel_width,panel_height,modes[index],frame) if operation=='sliding' && motion && !modes.empty?
        if operation=='awning'
          marker=sash.entities.add_group
          marker.name='SB Awning opening — outward'
          marker.layer=Sketchup.active_model.layers['SB_WINDOW_DIRECTION'] || Sketchup.active_model.layers.add('SB_WINDOW_DIRECTION')
          marker.set_attribute(Generators::DICTIONARY,'role','opening_direction')
          marker.set_attribute(Generators::DICTIONARY,'direction','outward')
          material=Catalogue.material(Sketchup.active_model,'SB Window opening direction marker',[100,104,108])
          base=front.offset(normal,sash_depth/2-1.mm)
          vector=normal.clone;vector.length=2.mm
          x=panel_width/2; length=[panel_height*0.3,220.mm].min
          tip=z+panel_height/2-length/2; head=[length*0.18,32.mm].min
          [[x,tip+length,x,tip],[x,tip,x-head,tip+head],[x,tip,x+head,tip+head]].each do |x0,z0,x1,z1|
            Generators.add_arrow_stroke(marker.entities,base,direction,vector,0,x0,z0,x1,z1,2.mm,material)
          end
        end
        add_winder(window, front, direction, normal, z, panel_width, frame) if operation=='awning' && spec.fetch('include_winder',true)
      end
      window.set_attribute(Generators::DICTIONARY, 'sash_geometry_version', 1)
      window.set_attribute(Generators::DICTIONARY, 'is_open', false)
    end

    # A mixed slider has one full-width fixed lite and one independently
    # configured sliding band. This is deliberately separate from the generic
    # cell loop because the fixed band has one pane while the sliding band can
    # have two to six panels on separate tracks.
    def build_mixed_sliding(window, spec, origin, direction, depth, sill, width, height, frame_width, frame, glass)
      count = Integer(spec.fetch('panel_count', 2))
      raise ArgumentError, 'Choose between two and six sliding panels.' unless count.between?(2,6)
      layout = spec.fetch('band_layout')
      ratio = Float(spec.fetch('bottom_band_percent',50)) / 100
      raise ArgumentError, 'Bottom panel height must be between 20 and 80 percent.' unless ratio.between?(0.2,0.8)

      clear_width = width - 2 * frame_width
      clear_height = height - 2 * frame_width
      lower_height = clear_height * ratio
      upper_height = clear_height - lower_height
      bands = if layout == 'sliding_above_sliding'
                [{ operation:'sliding', count:count, z:0, height:lower_height, name:'lower' },
                 { operation:'sliding', count:count, z:lower_height, height:upper_height, name:'upper' }]
              elsif layout == 'fixed_above_sliding'
                [{ operation:'sliding', count:count, z:0, height:lower_height, name:'lower' },
                 { operation:'fixed', count:1, z:lower_height, height:upper_height, name:'upper' }]
              else
                [{ operation:'fixed', count:1, z:0, height:lower_height, name:'lower' },
                 { operation:'sliding', count:count, z:lower_height, height:upper_height, name:'upper' }]
              end
      normal = depth.normalize
      modes = spec['panel_modes'].to_s.split(',').map(&:strip)
      if modes.empty?
        fixed_index = spec.fetch('opening_direction', 'left') == 'right' ? count - 1 : 0
        modes = Array.new(count) { |index| index == fixed_index ? 'fixed' : (index < fixed_index ? 'right' : 'left') }
      end
      raise ArgumentError, 'Set one fixed, left or right mode for each sliding panel.' unless modes.length == count && modes.all? { |mode| %w[fixed left right].include?(mode) }

      bands.each do |band|
        sliding = band[:operation] == 'sliding'
        band_count = band[:count]
        overlap = sliding ? 20.mm : 0.mm
        panel_width = (clear_width + (band_count - 1) * overlap) / band_count
        track_count = sliding ? band_count : 1
        track_depth = depth.length / track_count
        sash_depth = [30.mm, track_depth * 0.8].min
        rail = [30.mm, panel_width / 5, band[:height] / 5].min
        band_count.times do |index|
          x = frame_width + index * (panel_width - overlap)
          z = sill + frame_width + band[:z]
          track = sliding ? index : 0
          front = origin.offset(direction,x).offset(normal,track * track_depth + (track_depth - sash_depth) / 2)
          sash = window.entities.add_group
          sash.name = "SB Window sash #{index + 1} — #{band[:operation]} — #{band[:name]}"
          sash.layer = Sketchup.active_model.layers['SB_WINDOW_SASHES'] || Sketchup.active_model.layers.add('SB_WINDOW_SASHES')
          sash.set_attribute(Generators::DICTIONARY,'role','window_sash')
          sash.set_attribute(Generators::DICTIONARY,'sash_index',index)
          sash.set_attribute(Generators::DICTIONARY,'operation',sliding && modes[index]=='fixed' ? 'fixed' : band[:operation])
          sash.set_attribute(Generators::DICTIONARY,'band',band[:name])
          sash_vector = normal.clone
          sash_vector.length = sash_depth
          members = sash.entities.add_group
          members.name = 'SB Sash framing'
          members.layer = Sketchup.active_model.layers['SB_WINDOW_FRAMES']
          g = Generators
          g.add_rect_prism(members.entities,front,front.offset(direction,rail),sash_vector,z,z + band[:height],frame)
          g.add_rect_prism(members.entities,front.offset(direction,panel_width - rail),front.offset(direction,panel_width),sash_vector,z,z + band[:height],frame)
          g.add_rect_prism(members.entities,front.offset(direction,rail),front.offset(direction,panel_width - rail),sash_vector,z,z + rail,frame)
          g.add_rect_prism(members.entities,front.offset(direction,rail),front.offset(direction,panel_width - rail),sash_vector,z + band[:height] - rail,z + band[:height],frame)
          pane = sash.entities.add_group
          pane.name = "SB Glass pane #{index + 1} — #{band[:name]}"
          pane.layer = Sketchup.active_model.layers['SB_WINDOW_GLASS']
          a = front.offset(direction,rail).offset(normal,sash_depth / 2)
          b = front.offset(direction,panel_width - rail).offset(normal,sash_depth / 2)
          g.face_with_material(pane.entities,[a.offset(Z_AXIS,z + rail),b.offset(Z_AXIS,z + rail),b.offset(Z_AXIS,z + band[:height] - rail),a.offset(Z_AXIS,z + band[:height] - rail)],glass)
          next unless sliding

          destination = case modes[index]
                        when 'left' then index - 1
                        when 'right' then index + 1
                        else index
                        end
          raise ArgumentError, 'A sliding panel cannot slide beyond the frame.' unless destination.between?(0,count - 1)
          next if index == destination
          motion_vector = direction.clone
          motion_vector.length = (index - destination).abs * (panel_width - overlap)
          motion_vector.reverse! if index > destination
          sash.set_attribute(Generators::DICTIONARY,'open_transform',Geom::Transformation.translation(motion_vector).to_a)
          add_sliding_marker(sash,front,direction,normal,z,panel_width,band[:height],modes[index],frame)
        end
      end
      window.set_attribute(Generators::DICTIONARY,'sash_geometry_version',2)
      window.set_attribute(Generators::DICTIONARY,'is_open',false)
    end

    def add_sliding_marker(sash,front,direction,normal,z,width,height,mode,material)
      return unless %w[left right].include?(mode)
      marker=sash.entities.add_group
      marker.name="SB Window opening direction — slide #{mode}"
      marker.layer=Sketchup.active_model.layers['SB_WINDOW_DIRECTION'] || Sketchup.active_model.layers.add('SB_WINDOW_DIRECTION')
      marker.set_attribute(Generators::DICTIONARY,'role','opening_direction')
      marker.set_attribute(Generators::DICTIONARY,'direction',mode)
      marker_material=Catalogue.material(Sketchup.active_model,'SB Window opening direction marker',[100,104,108])
      base=front.offset(normal,[2.mm,normal.length].min)
      vector=normal.clone
      vector.length=2.mm
      centre=width/2.0
      length=[width*0.34,180.mm].min
      head=[length*0.22,36.mm].min
      tip=mode=='right' ? centre+length/2.0 : centre-length/2.0
      tail=mode=='right' ? centre-length/2.0 : centre+length/2.0
      elevation=z+height*0.53
      g=Generators
      g.add_arrow_stroke(marker.entities,base,direction,vector,0,tail,elevation,tip,elevation,2.mm,marker_material)
      back=mode=='right' ? -head : head
      g.add_arrow_stroke(marker.entities,base,direction,vector,0,tip,elevation,tip+back,elevation+head*0.62,2.mm,marker_material)
      g.add_arrow_stroke(marker.entities,base,direction,vector,0,tip,elevation,tip+back,elevation-head*0.62,2.mm,marker_material)
    end

    def add_winder(window, front, direction, normal, z, width, material)
      model=Sketchup.active_model
      group=window.entities.add_group
      group.name='SB Awning chain winder — generic'
      group.layer=model.layers['SB_WINDOW_HARDWARE'] || model.layers.add('SB_WINDOW_HARDWARE')
      group.set_attribute(Generators::DICTIONARY,'role','awning_winder')
      group.set_attribute(Generators::DICTIONARY,'supplier_verified',false)
      group.transformation=Geom::Transformation.axes(front.offset(direction,width/2).offset(Z_AXIS,z),direction,normal,Z_AXIS)
      GarageHardware.box(group,group.layer,material,'Winder housing',-60.mm,25.mm,0,120.mm,35.mm,25.mm)
      GarageHardware.cylinder(group,group.layer,material,'Crank spindle',[0,45.mm,25.mm],[0,45.mm,45.mm],6.mm)
      GarageHardware.box(group,group.layer,material,'Crank handle',0,39.mm,39.mm,45.mm,12.mm,12.mm)
    end

    def build_louvres(window, spec, origin, direction, depth, sill, width, height, frame_width, frame, glass)
      count = [(height.to_mm / 150.0).ceil, 2].max
      clear_height = height - 2 * frame_width
      pitch = clear_height / count
      blade_material = spec['window_type'] == 'louvre_glass' ? glass : frame
      normal = depth.normalize
      start = origin.offset(direction, frame_width).offset(normal, depth.length / 2)
      finish = start.offset(direction, width - 2 * frame_width)
      count.times do |index|
        blade = window.entities.add_group
        blade.name = "SB Louvre blade #{index + 1}"
        blade.layer = Sketchup.active_model.layers['SB_WINDOW_SASHES'] || Sketchup.active_model.layers.add('SB_WINDOW_SASHES')
        blade.set_attribute(Generators::DICTIONARY, 'role', 'window_sash')
        blade.set_attribute(Generators::DICTIONARY, 'sash_index', index)
        z = sill + frame_width + index * pitch
        thickness = normal.clone; thickness.length = 6.mm
        Generators.add_rect_prism(blade.entities, start, finish, thickness, z, z + pitch, blade_material)
        pivot = start.offset(Z_AXIS,z+pitch/2)
        blade.set_attribute(Generators::DICTIONARY, 'open_transform', Geom::Transformation.rotation(pivot,direction,60.degrees).to_a)
      end
      window.set_attribute(Generators::DICTIONARY, 'sash_geometry_version', 1)
      window.set_attribute(Generators::DICTIONARY, 'is_open', false)
      window.set_attribute(Generators::DICTIONARY, 'louvre_detail_scope', 'Individual operable blades; supplier seals and control linkage pending')
    end

    def toggle(window, clicked_sash = nil)
      if clicked_sash && clicked_sash.get_attribute(Generators::DICTIONARY,'operation')=='awning'
        opening=!clicked_sash.get_attribute(Generators::DICTIONARY,'is_open',false)
        clicked_sash.transformation=opening ? Geom::Transformation.new(clicked_sash.get_attribute(Generators::DICTIONARY,'open_transform')) : Geom::Transformation.new
        clicked_sash.set_attribute(Generators::DICTIONARY,'is_open',opening)
        return
      end
      opening = !window.get_attribute(Generators::DICTIONARY, 'is_open', false)
      body=Generators.assembly_body(window)
      moving = body.entities.grep(Sketchup::Group).select { |g| g.get_attribute(Generators::DICTIONARY, 'open_transform') }
      raise ArgumentError, 'This window does not yet have an opening interaction.' if moving.empty?
      moving.each do |sash|
        sash.transformation = opening ? Geom::Transformation.new(sash.get_attribute(Generators::DICTIONARY, 'open_transform')) : Geom::Transformation.new
        sash.set_attribute(Generators::DICTIONARY,'is_open',opening)
      end
      window.set_attribute(Generators::DICTIONARY, 'is_open', opening)
    end

    def install_interaction
      return if @interaction_installed
      UI.add_context_menu_handler do |menu|
        window = Sketchup.active_model.selection.grep(Sketchup::Group).find { |g| g.get_attribute(Generators::DICTIONARY, 'sash_geometry_version') }
        body=window && Generators.assembly_body(window)
        if window && body.entities.grep(Sketchup::Group).any? { |g| g.get_attribute(Generators::DICTIONARY, 'open_transform') }
          menu.add_item('Solid Building Group — Open / close window') do
            SolidBuildingGroupBuild.with_operation('SBG open / close window') { |_model| toggle(window) }
          end
        end
      end
      @interaction_installed = true
    end
  end
end
