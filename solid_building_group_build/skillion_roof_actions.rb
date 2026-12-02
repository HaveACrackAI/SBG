# frozen_string_literal: true
require 'json'

module SolidBuildingGroupBuild
  # Explicit owner actions only. Assessment and editor opening never call replace.
  module SkillionRoofActions
    extend self
    D = 'solid_building_group_build'
    FLASHING_KEY = 'skillion_action_source_edge'

    def numeric(value, label, range = nil)
      number = Float(value)
      raise "#{label} must be a finite measurement" unless number.finite?
      raise "#{label} is outside the supported range" if range && !range.cover?(number)
      number
    end

    def layout(parameters)
      outline = parameters.fetch('traced_wall_outline_mm').map do |point|
        raise 'Saved wall footprint points need X and Y' unless point.is_a?(Array) && point.length == 2
        point.map { |value| numeric(value, 'Wall footprint coordinate') }
      end
      points = outline.map { |xy| Geom::Point3d.new(xy[0].mm, xy[1].mm, 0) }
      CompoundRoof.validate_points!(points)
      abutments = Array(parameters['source_abutment_edges'] || parameters['abutment_edges']).map { |value| Integer(value) }.uniq
      exposed = parameters.key?('source_exposed_abutment_edges') ?
        Array(parameters['source_exposed_abutment_edges']).map { |value| Integer(value) }.uniq : abutments.dup
      raise 'Saved abutment edge is outside the wall footprint' unless (abutments + exposed).all? { |index| index.between?(0, outline.length - 1) }
      raise 'Exposed abutment has no wall-abutment edge' unless (exposed - abutments).empty?
      offsets = parameters['source_edge_eaves_mm']
      offsets ||= Array.new(outline.length, Array(parameters['edge_eaves_mm']).map { |value| numeric(value, 'Saved eave width', 0.0..2000.0) }.max || 0.0)
      raise 'Saved per-edge eaves no longer match the wall footprint' unless offsets.length == outline.length
      offsets = offsets.map { |value| numeric(value, 'Saved eave width', 0.0..2000.0) }
      roof, sources = CompoundRoof.offset_external_eaves(points, abutments, offsets)
      generated = CompoundRoof.orthogonal_outline_mm(roof)
      current = parameters.fetch('roof_outline_mm')
      raise 'Saved roof outline needs valid X and Y coordinates' unless current.is_a?(Array) && current.all? { |xy| xy.is_a?(Array) && xy.length == 2 && xy.all? { |value| Float(value).finite? } }
      # Legacy shaped roofs saved one uniform eave value and no source map.
      # Accept that reconstruction only when it reproduces the actual saved roof.
      matched = false
      if current.length == generated.length
        generated.length.times do |start|
          [1, -1].each do |direction|
            order = current.length.times.map { |index| (start + direction * index) % current.length }
            next unless current.each_with_index.all? { |xy, index| xy.zip(generated[order[index]]).all? { |a, b| (Float(a) - b).abs <= 0.01 } }
            sources = order.map { |index| sources[direction == 1 ? index : (index - 1) % sources.length] }
            matched = true
            break
          end
          break if matched
        end
      end
      raise 'Saved eaves cannot reproduce this roof outline; no geometry has been changed' unless matched
      {outline: outline, offsets: offsets, abutments: abutments, exposed: exposed, sources: sources}
    end

    def plan(parameters, action:, source_edge:, value: nil)
      state = layout(parameters)
      index = Integer(source_edge)
      raise 'Choose a saved wall-footprint edge' unless index.between?(0, state[:outline].length - 1)
      offsets, abutments, exposed = state.values_at(:offsets, :abutments, :exposed).map(&:dup)
      case action
      when :eave
        raise 'Clear the wall abutment before adjusting its eave' if abutments.include?(index)
        offsets[index] = numeric(value, 'Eave width', 0.0..2000.0)
      when :abutment, :exposed_abutment
        active = action == :abutment ? abutments.include?(index) : exposed.include?(index)
        if active
          abutments.delete(index) if action == :abutment
          exposed.delete(index)
        else
          abutments << index unless abutments.include?(index)
          action == :exposed_abutment ? exposed.push(index) : exposed.delete(index)
        end
      else
        raise 'Unknown skillion edge action'
      end
      rebuild(parameters, offsets: offsets, abutments: abutments, exposed: exposed)
    end

    def rebuild(parameters, offsets:, abutments:, exposed:)
      state = layout(parameters)
      raise 'Per-edge eaves do not match the saved wall footprint' unless offsets.length == state[:outline].length
      offsets = offsets.map { |value| numeric(value, 'Eave width', 0.0..2000.0) }
      abutments = abutments.map { |value| Integer(value) }.uniq
      exposed = exposed.map { |value| Integer(value) }.uniq
      raise 'Abutment edge is outside the saved wall footprint' unless (abutments + exposed).all? { |edge| edge.between?(0, state[:outline].length - 1) }
      raise 'Exposed abutment needs a wall-abutment edge' unless (exposed - abutments).empty?
      points = state[:outline].map { |xy| Geom::Point3d.new(xy[0].mm, xy[1].mm, 0) }
      roof, sources = CompoundRoof.offset_external_eaves(points, abutments, offsets)
      result = JSON.parse(parameters.to_json)
      result.merge!(
        'roof_outline_mm' => CompoundRoof.orthogonal_outline_mm(roof),
        'source_edge_eaves_mm' => offsets, 'perimeter_source_edges' => sources,
        'source_abutment_edges' => abutments.uniq.sort,
        'source_exposed_abutment_edges' => exposed.uniq.sort,
        'edge_eaves_mm' => sources.map { |source| source && !abutments.include?(source) ? offsets[source] : 0.0 },
        'abutment_edges' => sources.each_index.select { |edge| abutments.include?(sources[edge]) },
        'exposed_abutment_edges' => sources.each_index.select { |edge| exposed.include?(sources[edge]) }
      )
      adjustments = parameters.fetch('gutter_edge_adjustments', {})
      unless adjustments.empty?
        by_source = state[:sources].each_with_index.to_h { |source, edge| [source, adjustments[edge.to_s]] }
        result['gutter_edge_adjustments'] = sources.each_with_index.each_with_object({}) do |(source, edge), rows|
          rows[edge.to_s] = by_source[source] if source && by_source[source]
        end
      end
      flashings = Array(result['finish_flashing_runs']).reject { |run| run.key?(FLASHING_KEY) }
      coordinates = result['roof_outline_mm']
      area = coordinates.each_with_index.sum { |a, edge| b = coordinates[(edge + 1) % coordinates.length]; a[0] * b[1] - b[0] * a[1] }
      sources.each_with_index do |source, edge|
        next unless source && abutments.include?(source)
        a, b = coordinates[edge], coordinates[(edge + 1) % coordinates.length]
        dx, dy = b[0] - a[0], b[1] - a[1]
        length = Math.hypot(dx, dy)
        inward = [-dy / length, dx / length].map { |coordinate| area.positive? ? coordinate : -coordinate }
        flashings << {FLASHING_KEY => source, 'name' => 'SBG skillion wall apron flashing',
                      'a' => a, 'b' => b, 'inward' => inward, 'width_mm' => 0.0, 'upstand_mm' => 150.0}
      end
      result['finish_flashing_runs'] = flashings unless flashings.empty? && !parameters.key?('finish_flashing_runs')
      result
    end

    # This is an explicit roof-form edit, never a compatibility conversion.
    def compound_parameters(parameters, gable_edge: nil, framing_material_id: nil)
      state = layout(parameters)
      result = rebuild(parameters, offsets: state[:offsets], abutments: state[:abutments], exposed: state[:exposed])
      identity = framing_material_id || parameters['roof_framing_material_id'] || parameters['framing_material_id']
      raise 'Choose the existing framing material before changing roof form' if identity.to_s.empty?
      pitch = numeric(parameters.fetch('pitch'), 'Roof pitch', 5.0..60.0)
      slope = Math.tan(pitch * Math::PI / 180.0) * numeric(parameters.fetch('slope_sign'), 'Slope direction')
      axis = Integer(parameters.fetch('slope_axis'))
      raise 'Invalid saved slope axis' unless [0, 1].include?(axis)
      base = parameters.fetch('roof_outline_mm').map do |xy|
        numeric(parameters.fetch('roof_reference_z_mm'), 'Roof height') + slope * (xy[axis] - parameters.fetch('roof_reference_coordinate_mm'))
      end.min
      selected = gable_edge.nil? ? nil : state[:sources].fetch(Integer(gable_edge))
      raise 'Choose a full roof edge rather than a short return' if !gable_edge.nil? && selected.nil?
      raise 'Clear the wall abutment before making this edge a gable' if selected && state[:abutments].include?(selected)
      result['perimeter_mm'] = result.fetch('roof_outline_mm').map { |x, y| [x, y, base] }
      bearing = numeric(parameters.fetch('bearing_level', base), 'Bearing height')
      result['wall_footprint_mm'] = state[:outline].map { |x, y| [x, y, bearing] }
      result['gable_edges'] = selected ? result.fetch('perimeter_source_edges').each_index.select { |edge| result['perimeter_source_edges'][edge] == selected } : []
      result['pitch_degrees'] = pitch
      result['roof_framing_material_id'] = identity
      {'spacing'=>'frame_spacing_mm', 'member_width'=>'member_width_mm', 'chord_depth'=>'truss_chord_depth_mm',
       'web_depth'=>'web_depth_mm', 'rafter_depth'=>'rafter_depth_mm', 'batten_spacing'=>'batten_spacing_mm',
       'batten_width'=>'batten_width_mm', 'batten_depth'=>'batten_depth_mm'}.each do |old, current|
        result[current] = numeric(parameters[old], current) if parameters.key?(old)
      end
      result['capping_material_id'] = parameters['barge_material_id'] if parameters['barge_material_id']
      result['include_eaves_lining'] = parameters['include_eaves'] if parameters.key?('include_eaves')
      result['show_framing'] = false
      result['framing_status'] = 'needs_generation'
      result['insert_gables'] = []
      result.delete('roof_shape')
      old_links = parameters.fetch('abutment_wall_pids', {})
      result['abutment_wall_pids'] = result.fetch('perimeter_source_edges').each_with_index.each_with_object({}) do |(source, edge), links|
        value = old_links[source.to_s] || old_links[source] if source
        links[edge.to_s] = value if value
      end
      result
    end

    def existing_framing_identity(group, parameters)
      explicit = parameters['roof_framing_material_id'] || parameters['framing_material_id']
      return explicit unless explicit.to_s.empty?
      identities = group.entities.filter_map do |part|
        next unless part.respond_to?(:get_attribute) && part.respond_to?(:layer) && part.layer.name == 'SB_ROOF_RAFTERS'
        part.get_attribute(D, 'material_id')
      end.reject { |identity| identity.to_s.empty? }.uniq
      raise 'The existing framing material could not be identified. Choose its material in the roof editor before changing roof form.' if identities.empty?
      return identities.first if identities.length == 1
      choices = identities.map(&:to_s)
      answer = UI.inputbox(['Existing framing material to retain'], [choices.first], [choices.join('|')], 'Change roof form: framing material')
      answer && choices.include?(answer.first.to_s) ? answer.first.to_s : nil
    end

    def start_form_conversion(group, action, reopen_editor: true)
      model = Sketchup.active_model
      raise 'Exit group editing before changing roof form' if model.active_path
      raise 'Select a valid shaped skillion roof' unless group&.valid? && group.get_attribute(D, 'kind') == 'skillion_roof'
      unless %i[full_gable add_insert_gable edit_insert_gable set_insert_ceiling clear_insert_ceiling].include?(action)
        raise 'Unknown roof-form action'
      end
      if %i[edit_insert_gable set_insert_ceiling clear_insert_ceiling].include?(action)
        UI.messagebox('No Insert Gable exists; use Add Insert Gable first.')
        return
      end
      raw = group.get_attribute(D, 'gable_parameters_json')
      parameters = JSON.parse(raw)
      pending = false
      confirm = lambda do |edge|
        next if pending
        text = 'This changes the single-slope roof into a hip/gable roof. Roof planes will change; framing must be generated for the new form. Existing material selections will be retained.'
        text += ' This first step commits the roof-form change and reopens the roof editor. Then choose Add Insert Gable to place the insert.' if action == :add_insert_gable
        next unless UI.messagebox(text + "\nContinue? Cancel keeps the original roof.", MB_OKCANCEL) == IDOK
        identity = existing_framing_identity(group, parameters)
        next unless identity
        update = compound_parameters(parameters, gable_edge: edge, framing_material_id: identity)
        pending = true
        model.select_tool(nil)
        UI.start_timer(0.1, false) do
          next unless group.valid? && Sketchup.active_model == model && !model.active_path
          raise 'The roof changed while this tool was open; start the roof-form action again' unless group.get_attribute(D, 'gable_parameters_json') == raw
          replacement = CompoundRoof.convert_shaped_skillion(group, update, 'SBG change skillion roof form')
          CompoundRoof.edit(replacement) if reopen_editor && replacement&.valid?
        rescue StandardError => error
          UI.messagebox("SBG roof form: #{error.message}")
        end
      end
      if action == :add_insert_gable
        confirm.call(nil)
      else
        model.select_tool(ToolPalette::Picker.new('SBG: click the roof edge to make a full gable. Esc cancels.') do |path, x, y, view|
          next unless path.include?(group)
          edge = picked_edge(group, parameters, x, y, view)
          confirm.call(edge) unless edge.nil?
        rescue StandardError => error
          UI.messagebox("SBG roof form: #{error.message}")
        end)
      end
    rescue StandardError => error
      UI.messagebox("SBG roof form: #{error.message}")
    end

    def picked_edge(group, parameters, x, y, view)
      axis = Integer(parameters.fetch('slope_axis'))
      pitch = numeric(parameters.fetch('pitch'), 'Roof pitch') * Math::PI / 180.0
      slope = Math.tan(pitch) * numeric(parameters.fetch('slope_sign'), 'Roof slope direction')
      points = parameters.fetch('roof_outline_mm').map do |xy|
        height = parameters.fetch('roof_reference_z_mm') + slope * (xy[axis] - parameters.fetch('roof_reference_coordinate_mm'))
        point = Geom::Point3d.new(xy[0].mm, xy[1].mm, height.mm).transform(group.transformation)
        view.screen_coords(point)
      end
      nearest = points.each_with_index.filter_map do |a, edge|
        b = points[(edge + 1) % points.length]
        dx, dy = b.x - a.x, b.y - a.y
        square = dx * dx + dy * dy
        next if square < 0.001
        fraction = [[((x - a.x) * dx + (y - a.y) * dy) / square, 0.0].max, 1.0].min
        [edge, Math.hypot(x - a.x - fraction * dx, y - a.y - fraction * dy)]
      end.min_by(&:last)
      nearest && nearest.last <= 24.0 ? nearest.first : nil
    end

    def start(group, action, reopen_editor: true)
      model = Sketchup.active_model
      raise 'Exit group editing before changing skillion roof edges' if model.active_path
      raise 'Select a valid shaped skillion roof' unless group&.valid? && group.get_attribute(D, 'kind') == 'skillion_roof'
      raise 'Unknown skillion edge action' unless %i[eave abutment exposed_abutment].include?(action)
      pending = false
      model.select_tool(ToolPalette::Picker.new('SBG skillion: click an outside roof edge. Esc cancels.') do |path, x, y, view|
        next if pending || !path.include?(group)
        raw = group.get_attribute(D, 'gable_parameters_json')
        parameters = JSON.parse(raw)
        state = layout(parameters)
        edge = picked_edge(group, parameters, x, y, view)
        source = edge && state[:sources][edge]
        unless source
          Sketchup.status_text = 'Click a roof edge corresponding to the saved wall footprint, rather than a short return.'
          next
        end
        if action == :eave && state[:abutments].include?(source)
          Sketchup.status_text = 'Clear the wall abutment before adjusting its eave.'
          next
        end
        input = if action == :eave
          MeasurementUnits.inputbox(['Eave overhang from wall to fascia (mm)'], [state[:offsets][source]], [''], 'SBG skillion eave', lengths: [0])
        end
        next if action == :eave && !input
        next if action == :eave && (numeric(input.first, 'Eave width', 0.0..2000.0) - state[:offsets][source]).abs <= 0.01
        update = plan(parameters, action: action, source_edge: source, value: input&.first)
        pending = true
        model.select_tool(nil)
        UI.start_timer(0.1, false) do
          next unless group.valid? && Sketchup.active_model == model && !model.active_path
          raise 'The roof changed while the edge tool was open; select the edge again' unless group.get_attribute(D, 'gable_parameters_json') == raw
          replacement = CompoundRoof.replace_shaped_skillion(group, update, 'SBG edit skillion roof edge') do |editing_model|
            SkillionWallInfills.rebuild_linked_returns(editing_model, group, source) if action == :abutment
          end
          CompoundRoof.edit_shaped_skillion(replacement) if reopen_editor && replacement&.valid?
        rescue StandardError => error
          UI.messagebox("SBG skillion roof edge: #{error.message}")
        end
      rescue StandardError => error
        UI.messagebox("SBG skillion roof edge: #{error.message}")
      end)
    rescue StandardError => error
      UI.messagebox("SBG skillion roof edge: #{error.message}")
    end
  end
end
