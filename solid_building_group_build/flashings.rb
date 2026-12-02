# frozen_string_literal: true
require_relative 'measurement_units'
require_relative 'roof_finish'
require_relative 'roof_details'
require_relative 'building_context'

module SolidBuildingGroupBuild
  module Flashings
    extend self
    D = 'solid_building_group_build'
    # Generic editable modelling profiles, not a fabrication schedule.
    PROFILES = {
      'Z-flashing' => { 'span_mm' => 75, 'height_mm' => 50, 'return_mm' => 75 },
      'Wall apron' => { 'span_mm' => 160, 'height_mm' => 150, 'return_mm' => 0 },
      'Barge capping' => { 'span_mm' => 160, 'height_mm' => 75, 'return_mm' => 0 },
      'Parapet capping' => { 'span_mm' => 250, 'height_mm' => 50, 'return_mm' => 50 }
    }.freeze

    def defaults(type)
      PROFILES.fetch(type).merge('profile' => type, 'length_mm' => 1000,
        'thickness_mm' => 1, 'colour' => 'Monument')
    end

    def section(p)
      PROFILES.fetch(p.fetch('profile'))
      w, h, r, t, length = %w[span_mm height_mm return_mm thickness_mm length_mm].map { |k| Float(p.fetch(k)) }
      raise ArgumentError, 'Enter positive dimensions and a non-negative return.' unless [w,h,t,length].all? { |n| n.finite? && n > 0 } && r.finite? && r >= 0
      raise ArgumentError, 'Sheet thickness must fit within the profile.' unless t * 2 < [w,h,length].min
      case p['profile']
      when 'Z-flashing'
        raise ArgumentError, 'The upper leg must be wider than the sheet thickness.' unless r > t * 2
        [[-r,h], [t,h], [t,t], [w,t], [w,0], [0,0], [0,h-t], [-r,h-t]]
      when 'Wall apron'
        [[0,0], [w,0], [w,t], [t,t], [t,h], [0,h]]
      when 'Barge capping'
        [[0,0], [w,0], [w,-t], [t,-t], [t,-h], [0,-h]]
      when 'Parapet capping'
        raise ArgumentError, 'The second drop must exceed the sheet thickness.' unless r > t * 2
        [[0,0], [w,0], [w,-r], [w-t,-r], [w-t,-t], [t,-t], [t,-h], [0,-h]]
      end
    end

    def material(model, colour)
      rgb = RoofDetails::COLOURS.fetch(colour)
      name = "SBG Flashing - Colorbond #{colour} - plain sheet"
      mat = model.materials[name]
      return mat if mat

      mat = model.materials.add(name)
      mat.color = Sketchup::Color.new(*rgb)
      mat.texture = nil
      mat.set_attribute(D, 'finish', 'plain_folded_colorbond')
      mat
    end

    def build(parent, p)
      profile = section(p)
      mat = material(Sketchup.active_model, p.fetch('colour'))
      # Length along X, cross-section in Y/Z. Use Rotate to orient the run.
      ends = [0, Float(p['length_mm'])].map { |x| profile.map { |y,z| [x,y,z] } }
      part = RoofFinish.folded(parent, "SBG #{p['profile']}", ends, mat, 'SB_ROOF_BARGE_CAPPING')
      part.set_attribute(D, 'kind', 'flashing')
      part.set_attribute(D, 'flashing_parameters_json', p.to_json)
      part
    end

    def definition(model, p)
      holder = model.active_entities.add_group
      begin
        part = build(holder, p)
        part.explode
        instance = holder.to_component
        definition = instance.definition
        definition.name = "SBG #{p['profile']}"
        definition.description = 'Editable plain Colorbond flashing; generic profile with 1 mm default model thickness. Set dimensions for the project.'
        definition.set_attribute(D, 'kind', 'flashing')
        definition.set_attribute(D, 'flashing_parameters_json', p.to_json)
        instance.erase!
        definition
      ensure
        holder.erase! if holder.valid?
      end
    end

    def settings(previous = defaults('Z-flashing'))
      pick = UI.inputbox(['Flashing profile'], [previous['profile']], [PROFILES.keys.join('|')], 'SBG Flashings')
      return unless pick
      p = pick.first == previous['profile'] ? previous.dup : defaults(pick.first).merge('colour' => previous['colour'])
      span_label = p['profile'] == 'Z-flashing' ? 'Lower leg (mm)' : 'Cover width (mm)'
      height_label = ['Barge capping','Parapet capping'].include?(p['profile']) ? 'Front drop (mm)' : 'Upstand (mm)'
      keys = %w[length_mm span_mm height_mm]
      fields = ['Run length (mm)', span_label, height_label]
      if ['Z-flashing','Parapet capping'].include?(p['profile'])
        keys << 'return_mm'
        fields << (p['profile'] == 'Z-flashing' ? 'Upper leg (mm)' : 'Rear drop (mm)')
      end
      keys += %w[thickness_mm colour]
      fields += ['Model sheet thickness (mm)', 'Colorbond colour']
      values = MeasurementUnits.inputbox(fields, keys.map { |k| p[k] }, keys.map { |k| k == 'colour' ? RoofDetails::COLOURS.keys.join('|') : '' }, 'SBG Flashing dimensions', lengths: keys.each_index.reject { |index| keys[index] == 'colour' })
      return unless values
      keys.zip(values).each { |k,v| p[k] = k == 'colour' ? v : Float(v) }
      section(p)
      p
    end

    def insert
      p = settings
      return unless p
      model = Sketchup.active_model
      context = BuildingContext.current(model)
      model.start_operation('Create SBG flashing', true)
      begin
        result = definition(model, p)
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
      if context
        # Reuse the native-placement completion observer without its library height lock.
        observer_class = Class.new(ComponentBrowser::TracePlacementObserver) do
          define_method(:stamp) do |active_model, placed|
            active_model.start_operation('Assign SBG flashing unit', true, false, true)
            begin
              placed.each do |instance|
                instance.set_attribute(D, 'kind', 'flashing')
                BuildingContext.stamp(instance, context)
              end
              active_model.commit_operation
            rescue StandardError
              active_model.abort_operation
              raise
            end
          end
        end
        observer = observer_class.new(model, result, {}, 0)
        model.add_observer(observer)
      end
      model.place_component(result)
    rescue StandardError => error
      observer.cleanup if observer
      UI.messagebox("SBG Flashings: #{error.message}")
    end

    def selected
      Sketchup.active_model.selection.grep(Sketchup::ComponentInstance).find { |i| i.definition.get_attribute(D, 'kind') == 'flashing' }
    end

    def update(instance, p, operation: true)
      section(p)
      model = Sketchup.active_model
      model.start_operation('Edit SBG flashing', true) if operation
      begin
        instance.make_unique
        temp = model.active_entities.add_group
        part = build(temp, p)
        replacement = part.to_component.definition
        target = instance.definition
        target.entities.clear!
        target.entities.add_instance(replacement, Geom::Transformation.new).explode
        target.set_attribute(D, 'flashing_parameters_json', p.to_json)
        target.name = "SBG #{p['profile']}"
        temp.erase!
        model.commit_operation if operation
      rescue StandardError
        model.abort_operation if operation
        raise
      end
    end

    def edit
      instance = selected
      return UI.messagebox('Select an SBG flashing component first.') unless instance
      p = settings(JSON.parse(instance.definition.get_attribute(D, 'flashing_parameters_json')))
      update(instance, p) if p
    rescue StandardError => error
      UI.messagebox("SBG Flashings: #{error.message}")
    end

    def install(menu = nil)
      return if @installed
      return unless menu
      flashing_menu = menu.add_submenu('Flashings')
      SolidBuildingGroupBuild.add_menu_command(flashing_menu, 'Insert flashing...', 'roof.svg') { insert }
      SolidBuildingGroupBuild.add_menu_command(flashing_menu, 'Edit selected flashing...', 'edit.svg') { edit }
      UI.add_context_menu_handler { |context| context.add_item('SBG - Edit flashing...') { edit } if selected }
      @installed = true
    end
  end
end
