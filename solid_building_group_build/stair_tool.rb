# frozen_string_literal: true
require_relative 'measurement_units'
require_relative 'stair_trace_workflow'

module SolidBuildingGroupBuild
  module StairTool
    extend self

    D = 'solid_building_group_build'
    DIRECTIONS = %w[+X -X +Y -Y].freeze
    MIN_RISER = 115.0
    MAX_RISER = 190.0
    MIN_GOING = 240.0
    MAX_GOING = 355.0
    MIN_2R_G = 550.0
    MAX_2R_G = 700.0
    MIN_PROJECT_WIDTH = 600.0
    MIN_LANDING_CLEARANCE = 1000.0
    MIN_HEADROOM = 2000.0

    def finite(value, label)
      number = Float(value)
      raise ArgumentError, "Invalid #{label}." unless number.finite?
      number
    rescue TypeError, ArgumentError
      raise ArgumentError, "Invalid #{label}."
    end

    def optional_number(value, label)
      return nil if value.nil? || value.to_s.strip.empty?
      finite(value, label)
    end

    def floor_data(floor)
      raw = floor.get_attribute(D, 'timber_floor_spec')
      raise ArgumentError, 'Select an SBG upper floor with saved floor metadata.' if raw.to_s.empty?
      JSON.parse(raw)
    rescue JSON::ParserError
      raise ArgumentError, 'The selected floor has invalid saved floor metadata.'
    end

    def rectangle_from_points(points)
      values = Array(points).map do |point|
        raise ArgumentError, 'The saved stair void is not a valid plan rectangle.' unless point.is_a?(Array) && point.length >= 2
        [finite(point[0], 'opening X coordinate'), finite(point[1], 'opening Y coordinate')]
      end
      raise ArgumentError, 'The saved stair void needs four plan corners.' unless values.length == 4
      xs = values.map(&:first).uniq.sort
      ys = values.map(&:last).uniq.sort
      raise ArgumentError, 'Only an axis-aligned rectangular stair void is currently supported.' unless xs.length == 2 && ys.length == 2
      corners = values.map { |x, y| [x, y] }.uniq
      expected = [[xs[0], ys[0]], [xs[0], ys[1]], [xs[1], ys[0]], [xs[1], ys[1]]]
      raise ArgumentError, 'The saved stair void corners do not form a rectangle.' unless (expected - corners).empty?
      [xs[0], ys[0], xs[1], ys[1]]
    end

    def saved_opening(floor, data = floor_data(floor))
      if data['stair_void_plan_mm']
        return {
          'id' => data.fetch('stair_void_id', 'stair_void_plan_mm'),
          'source' => 'existing cassette-floor void',
          'rect' => rectangle_from_points(data['stair_void_plan_mm'])
        }
      end
      openings = Array(data['stair_openings'])
      unless openings.empty?
        opening = openings.first
        rect = Array(opening['rect']).map { |value| finite(value, 'saved opening coordinate') }
        raise ArgumentError, 'The saved stair opening is invalid.' unless rect.length == 4 && rect[2] > rect[0] && rect[3] > rect[1]
        return {'id' => opening.fetch('id', 'stair-1'), 'source' => 'linked floor opening', 'rect' => rect}
      end
      raise ArgumentError, 'This floor has no saved stair void. Create or approve the floor opening before generating the stair.'
    end

    def floor_outline(data)
      points = data['outline_mm']
      return Array(data['footprint']) if points.nil? && Array(data['footprint']).length == 4
      values = Array(points).map { |point| [finite(point[0], 'floor outline X'), finite(point[1], 'floor outline Y')] }
      raise ArgumentError, 'The selected floor needs a saved outline for landing checks.' if values.empty?
      [values.map(&:first).min, values.map(&:last).min, values.map(&:first).max, values.map(&:last).max]
    end

    def direction_vectors(direction)
      case direction
      when '+X' then [[1.0, 0.0], [0.0, 1.0]]
      when '-X' then [[-1.0, 0.0], [0.0, -1.0]]
      when '+Y' then [[0.0, 1.0], [-1.0, 0.0]]
      when '-Y' then [[0.0, -1.0], [1.0, 0.0]]
      else raise ArgumentError, 'Direction must be +X, -X, +Y or -Y.'
      end
    end

    def actual_opening_dimensions(rect, direction)
      x = rect[2] - rect[0]
      y = rect[3] - rect[1]
      direction.end_with?('X') ? [y, x] : [x, y]
    end

    def landing_clearances(rect, floor_rect, direction, opening_length, run)
      # The upper end of the flight is fixed to the upper edge of the saved
      # opening. A shorter flight starts inside the void; a longer flight
      # extends beyond only the lower edge.
      lower_offset = opening_length - run
      case direction
      when '+X' then [rect[0] - floor_rect[0] + lower_offset, floor_rect[2] - rect[2]]
      when '-X' then [floor_rect[2] - rect[2] + lower_offset, rect[0] - floor_rect[0]]
      when '+Y' then [rect[1] - floor_rect[1] + lower_offset, floor_rect[3] - rect[3]]
      when '-Y' then [floor_rect[3] - rect[3] + lower_offset, rect[1] - floor_rect[1]]
      end
    end

    def floor_bottom(floor, data)
      value = optional_number(floor.get_attribute(D, 'floor_bottom_mm'), 'saved floor underside')
      value ||= optional_number(data['floor_bottom_mm'], 'saved floor underside')
      value ||= floor.bounds.min.z.to_mm if floor.respond_to?(:bounds)
      raise ArgumentError, 'The selected floor needs a saved underside level for the headroom check.' if value.nil?
      value
    end

    def requested_risers(values, overall_rise)
      method = values.fetch('sizing_method', 'Riser count')
      if method == 'Target riser height'
        target = finite(values['target_riser_height'], 'target riser height')
        raise ArgumentError, 'Target riser height must be positive.' unless target.positive?
        [(overall_rise / target).ceil, target]
      else
        [Integer(values.fetch('risers')), nil]
      end
    rescue TypeError, ArgumentError
      raise ArgumentError, 'Enter a whole-number riser count.' if method != 'Target riser height'
      raise
    end

    def spec(floor, values)
      data = floor_data(floor)
      opening = saved_opening(floor, data)
      direction = values.fetch('direction', '+Y').to_s.upcase
      raise ArgumentError, 'Direction must be +X, -X, +Y or -Y.' unless DIRECTIONS.include?(direction)

      lower = finite(values.fetch('lower_ffl', values.fetch('base', 0.0)), 'lower FFL')
      upper = optional_number(values['upper_ffl'], 'upper FFL')
      entered_rise = optional_number(values['overall_rise'], 'overall rise')
      stored_top = optional_number(floor.get_attribute(D, 'floor_top_mm'), 'saved floor top')
      stored_top ||= optional_number(data['floor_top_mm'], 'saved floor top')
      upper ||= stored_top if entered_rise.nil?
      raise ArgumentError, 'Enter either the upper FFL or the overall rise.' if upper.nil? && entered_rise.nil?
      upper ||= lower + entered_rise
      overall = upper - lower
      raise ArgumentError, 'Upper FFL must be above lower FFL.' unless overall.positive?
      if entered_rise && (entered_rise - overall).abs > 1.0
        raise ArgumentError, "Upper FFL and overall rise disagree by #{MeasurementUnits.format_length_mm((entered_rise - overall).abs)}."
      end

      risers, target = requested_risers(values, overall)
      rise = overall / risers
      going = finite(values.fetch('going'), 'going')
      width = finite(values.fetch('width'), 'stair width')
      tread_count = risers - 1
      run = tread_count * going

      actual_width, actual_length = actual_opening_dimensions(opening['rect'], direction)
      entered_width = optional_number(values['opening_width'], 'opening width') || actual_width
      entered_length = optional_number(values['opening_length'], 'opening length') || actual_length
      raise ArgumentError, "Entered opening width exceeds the saved opening by #{MeasurementUnits.format_length_mm((entered_width - actual_width))}." if entered_width > actual_width + 1.0
      raise ArgumentError, "Entered opening length exceeds the saved opening by #{MeasurementUnits.format_length_mm((entered_length - actual_length))}." if entered_length > actual_length + 1.0
      opening_width = [entered_width, actual_width].min
      opening_length = [entered_length, actual_length].min

      errors = []
      errors << 'Use 2-18 risers per straight flight.' unless risers.between?(2, 18)
      errors << "Final riser #{MeasurementUnits.format_length_mm(rise)} is outside 115-190 mm." unless rise.between?(MIN_RISER, MAX_RISER)
      errors << "Going #{MeasurementUnits.format_length_mm(going)} is outside 240-355 mm." unless going.between?(MIN_GOING, MAX_GOING)
      comfort = 2 * rise + going
      errors << "2R + G is #{MeasurementUnits.format_length_mm(comfort)}; it must be 550-700 mm." unless comfort.between?(MIN_2R_G, MAX_2R_G)
      errors << "Stair width #{MeasurementUnits.format_length_mm(width)} is below the SBG project minimum of #{MeasurementUnits.format_length_mm(MIN_PROJECT_WIDTH)}." if width < MIN_PROJECT_WIDTH
      errors << 'Stair width must be positive.' unless width.positive?
      errors << "Stair width exceeds the available opening width by #{MeasurementUnits.format_length_mm((width - opening_width))}." if width > opening_width + 0.01
      lower_extension = [run - opening_length, 0.0].max
      lower_landing, upper_landing = landing_clearances(opening['rect'], floor_outline(data), direction, opening_length, run)
      errors << "Lower landing plan clearance is #{MeasurementUnits.format_length_mm(lower_landing)}; SBG requires at least #{MeasurementUnits.format_length_mm(MIN_LANDING_CLEARANCE)}." if lower_landing < MIN_LANDING_CLEARANCE
      errors << "Upper landing plan clearance is #{MeasurementUnits.format_length_mm(upper_landing)}; SBG requires at least #{MeasurementUnits.format_length_mm(MIN_LANDING_CLEARANCE)}." if upper_landing < MIN_LANDING_CLEARANCE
      underside = floor_bottom(floor, data)
      entry_step = lower_extension.positive? ? [(lower_extension / going).floor + 1, tread_count].min : 0
      entry_surface = lower + entry_step * rise
      headroom = lower_extension.positive? ? underside - entry_surface : nil
      if headroom && headroom < MIN_HEADROOM
        errors << "Headroom where the lower flight enters the opening is #{MeasurementUnits.format_length_mm(headroom)}; SBG requires at least #{MeasurementUnits.format_length_mm(MIN_HEADROOM)}."
      end
      raise ArgumentError, errors.join("\n") unless errors.empty?

      side_clearance = opening_width - width
      {
        'direction' => direction, 'lower_ffl' => lower, 'upper_ffl' => upper, 'overall_rise' => overall,
        'risers' => risers, 'target_riser_height' => target, 'rise' => rise, 'tread_count' => tread_count,
        'going' => going, 'run' => run, 'width' => width, 'opening_id' => opening['id'],
        'opening_source' => opening['source'], 'opening_rect' => opening['rect'], 'opening_width' => opening_width,
        'opening_length' => opening_length, 'actual_opening_width' => actual_width,
        'actual_opening_length' => actual_length, 'side_clearance_each' => side_clearance / 2.0,
        'lower_extension' => lower_extension, 'run_inside_opening' => [run, opening_length].min,
        'lower_landing_clearance' => lower_landing, 'upper_landing_clearance' => upper_landing,
        'floor_bottom' => underside, 'headroom_at_opening' => headroom, 'comfort_2r_g' => comfort,
        'validation_status' => 'passed SBG dimensional checks; structural design and full NCC review remain required'
      }
    end

    def summary(p)
      [
        "Direction of rise: #{p['direction']}",
        "Final riser: #{MeasurementUnits.format_length_mm(p['rise'])} (#{p['risers']} risers)",
        "Treads: #{p['tread_count']} at #{MeasurementUnits.format_length_mm(p['going'])} going",
        "Total run: #{MeasurementUnits.format_length_mm(p['run'])}",
        "Stair/opening width: #{MeasurementUnits.format_length_mm(p['width'])} / #{MeasurementUnits.format_length_mm(p['opening_width'])}",
        "Opening length: #{MeasurementUnits.format_length_mm(p['opening_length'])}",
        (p['lower_extension'].positive? ? "Lower-flight extension beyond opening: #{MeasurementUnits.format_length_mm(p['lower_extension'])}" : "Unused opening length below flight: #{MeasurementUnits.format_length_mm((p['opening_length'] - p['run']))}"),
        "Side clearance: #{MeasurementUnits.format_length_mm(p['side_clearance_each'])} each side",
        (p['headroom_at_opening'] ? "Headroom at lower opening edge: #{MeasurementUnits.format_length_mm(p['headroom_at_opening'])}" : 'Headroom at lower opening edge: flight remains wholly within the void'),
        "Plan landing clearances: lower #{MeasurementUnits.format_length_mm(p['lower_landing_clearance'])}, upper #{MeasurementUnits.format_length_mm(p['upper_landing_clearance'])}",
        'The saved floor void will be reused; the floor, walls and dwarf wall will not be rebuilt.'
      ].join("\n")
    end

    def placement_transform(p)
      up, left = direction_vectors(p['direction'])
      rect = p['opening_rect']
      centre = [(rect[0] + rect[2]) / 2.0, (rect[1] + rect[3]) / 2.0]
      half_length = p['actual_opening_length'] / 2.0
      high_centre = [centre[0] + up[0] * half_length, centre[1] + up[1] * half_length]
      low_centre = [high_centre[0] - up[0] * p['run'], high_centre[1] - up[1] * p['run']]
      origin = [low_centre[0] - left[0] * p['width'] / 2.0, low_centre[1] - left[1] * p['width'] / 2.0, 0.0]
      Geom::Transformation.axes(
        Geom::Point3d.new(origin.map(&:mm)),
        Geom::Vector3d.new(left[0], left[1], 0),
        Geom::Vector3d.new(up[0], up[1], 0),
        Z_AXIS
      )
    end

    def add_plan_graphics(model, stair, p)
      return StairTraceWorkflow.add_graphics(model, stair, p) if %w[trace manual outline].include?(p['workflow'])
      tag = model.layers['SB_STAIR_PLAN_GRAPHICS'] || model.layers.add('SB_STAIR_PLAN_GRAPHICS')
      # Each floor plan cuts at its own level, so keep one identical annotation
      # set just above each connected FFL. Sections hide this tag entirely.
      [p['lower_ffl'], p['upper_ffl']].uniq.map do |floor_level|
        graphics = stair.entities.add_group
        graphics.name = "SB Stair plan numbers and UP arrow - FFL #{floor_level.round}"
        graphics.layer = tag
        # Keep the plan annotations immediately below the standard 2000 mm
        # plan cut so the rising treads cannot cover them on the lower plan.
        z = floor_level + 1990.0
        p['tread_count'].times do |index|
          # Alternate tread numbers remain legible at drawing scale: tread 1 is
          # unlabelled, tread 2 labelled, then repeat one off / one on.
          next if index.even?
          y = (index + 0.5) * p['going']
          graphics.entities.add_text((index + 1).to_s, Geom::Point3d.new((p['width'] / 2.0).mm, y.mm, z.mm))
        end
        start_y = [p['going'], p['run'] * 0.2].max
        end_y = [p['run'] - p['going'], p['run'] * 0.8].min
        x = p['width'] / 2.0
        arrow = graphics.entities.add_edges(
          Geom::Point3d.new(x.mm, start_y.mm, z.mm),
          Geom::Point3d.new(x.mm, end_y.mm, z.mm)
        )
        tip = Geom::Point3d.new(x.mm, end_y.mm, z.mm)
        arrow += graphics.entities.add_edges(tip, Geom::Point3d.new((x - 120).mm, (end_y - 180).mm, z.mm))
        arrow += graphics.entities.add_edges(tip, Geom::Point3d.new((x + 120).mm, (end_y - 180).mm, z.mm))
        arrow.each { |edge| edge.layer = graphics.layer }
        graphics.entities.add_text('UP', Geom::Point3d.new((x + 90).mm, ((start_y + end_y) / 2.0).mm, z.mm))
        graphics.set_attribute(D, 'role', 'stair_plan_graphics')
        graphics.set_attribute(D, 'plan_floor_level_mm', floor_level)
        graphics
      end
    end

    # Upgrade an existing stair without rebuilding or moving any physical stair
    # member. Only its generated plan annotation groups are replaced.
    def refresh_plan_graphics(model, stair)
      raw = stair.get_attribute(D, 'stair_spec_json')
      raise 'Stair has no saved specification.' unless raw
      specification = JSON.parse(raw)
      previous = stair.entities.grep(Sketchup::Group).select do |group|
        group.get_attribute(D, 'role') == 'stair_plan_graphics'
      end
      model.start_operation('SBG refresh stair plan graphics', true)
      begin
        stair.entities.erase_entities(previous) unless previous.empty?
        result = add_plan_graphics(model, stair, specification)
        model.commit_operation
        result
      rescue StandardError
        model.abort_operation
        raise
      end
    end

    def build(model, p)
      stair = model.entities.add_group
      stair.name = 'SB Straight timber stair - floor linked'
      stair.layer = model.layers['SB_STAIRS'] || model.layers.add('SB_STAIRS')
      material = Catalogue.material(model, 'SB Timber stair - preliminary', [181, 142, 92])
      rise = p['rise']; going = p['going']; width = p['width']; base = p['lower_ffl']; run = p['run']
      box = lambda { |name, tag, rect, z0, z1| SlabTool.prism(stair, name, tag, rect, z0, z1, material) }

      p['tread_count'].times do |index|
        box.call("Tread #{index + 1}", 'SB_STAIR_TREADS', [65, index * going, width - 65, (index + 1) * going], base + (index + 1) * rise - 32, base + (index + 1) * rise)
      end
      p['risers'].times do |index|
        box.call("Closed riser #{index + 1}", 'SB_STAIR_RISERS', [65, index * going, width - 65, index * going + 18], base + index * rise, base + (index + 1) * rise)
      end

      [42.5, width - 42.5].each do |x|
        GableRoof.member(stair, 'Timber stringer - section allowance', [x, 100, base + rise + 100 * rise / going - 100], [x, run, p['upper_ffl'] - 100], 45, 250, material, 'SB_STAIR_STRINGERS')
        GableRoof.member(stair, 'Continuous stair handrail', [x, 0, base + rise + 880], [x, run, p['upper_ffl'] + 880], 40, 40, material, 'SB_HANDRAILS')
        count = (run / 100).ceil
        (0..count).each do |index|
          y = run * index / count
          bottom = base + [[(y / going).floor + 1, p['risers']].min, 1].max * rise
          top = base + rise + y * rise / going + 860
          box.call('Stair vertical baluster', 'SB_STAIR_BALUSTERS', [x - 12.5, y - 12.5, x + 12.5, y + 12.5], bottom, top)
        end
      end

      # Guards belong to the saved opening, not to the potentially longer
      # flight. The upper landing edge stays open.
      side = (p['actual_opening_width'] - width) / 2.0
      u0 = -side; u1 = width + side; v0 = run - p['actual_opening_length']; v1 = run
      [[[u0, v0], [u0, v1]], [[u1, v0], [u1, v1]], [[u0, v0], [u1, v0]]].each do |a, b|
        distance = Math.hypot(b[0] - a[0], b[1] - a[1])
        count = (distance / 100).ceil
        GableRoof.member(stair, 'Upper void guard rail', [a[0], a[1], p['upper_ffl'] + 980], [b[0], b[1], p['upper_ffl'] + 980], 40, 40, material, 'SB_STAIR_VOID_GUARD')
        (0..count).each do |index|
          x = a[0] + (b[0] - a[0]) * index / count
          y = a[1] + (b[1] - a[1]) * index / count
          box.call('Upper void guard baluster', 'SB_STAIR_VOID_GUARD', [x - 12.5, y - 12.5, x + 12.5, y + 12.5], p['upper_ffl'], p['upper_ffl'] + 960)
        end
      end

      add_plan_graphics(model, stair, p)
      stair.transform!(placement_transform(p))
      stair.set_attribute(D, 'kind', 'stair')
      stair.set_attribute(D, 'stair_spec_json', p.to_json)
      link = {'opening_id' => p['opening_id'], 'opening_source' => p['opening_source'], 'rect' => p['opening_rect']}
      stair.set_attribute(D, 'linked_floor_opening_json', link.to_json)
      stair.set_attribute(D, 'requires_engineering_review', true)
      stair
    end

    def link_stair_to_floor(floor, stair)
      ids = JSON.parse(floor.get_attribute(D, 'linked_stair_pids_json', '[]'))
      ids << stair.persistent_id
      floor.set_attribute(D, 'linked_stair_pids_json', ids.uniq.to_json)
    rescue JSON::ParserError
      floor.set_attribute(D, 'linked_stair_pids_json', [stair.persistent_id].to_json)
    end

    def unlink_stair_from_floor(floor, stair)
      ids = JSON.parse(floor.get_attribute(D, 'linked_stair_pids_json', '[]'))
      floor.set_attribute(D, 'linked_stair_pids_json', ids.reject { |id| id == stair.persistent_id }.to_json)
    rescue JSON::ParserError
      nil
    end

    def insert(model, floor, values, replacing: nil)
      raise ArgumentError, 'Exit group editing before creating a stair.' if model.active_path
      p = spec(floor, values)
      duplicate = model.entities.grep(Sketchup::Group).find do |group|
        next false if replacing && group == replacing
        raw = group.get_attribute(D, 'stair_spec_json')
        next false if raw.to_s.empty?
        saved = JSON.parse(raw) rescue {}
        saved['host_floor_pid'] == floor.persistent_id && saved['opening_id'] == p['opening_id']
      end
      raise ArgumentError, 'This saved floor opening already has a linked stair. Select that stair and use Edit.' if duplicate
      p['host_floor_pid'] = floor.persistent_id
      stair = build(model, p)
      link_stair_to_floor(floor, stair)
      stair
    end

    def input_values(floor, existing = nil)
      data = floor_data(floor)
      opening = saved_opening(floor, data)
      x_length = opening['rect'][2] - opening['rect'][0]
      y_length = opening['rect'][3] - opening['rect'][1]
      direction = existing&.fetch('direction', nil) || (x_length >= y_length ? '+X' : '+Y')
      direction = '+Y' unless DIRECTIONS.include?(direction)
      actual_width, actual_length = actual_opening_dimensions(opening['rect'], direction)
      top = optional_number(floor.get_attribute(D, 'floor_top_mm'), 'saved floor top') || existing&.fetch('upper_ffl', nil) || 3000.0
      lower = existing&.fetch('lower_ffl', nil) || existing&.fetch('base', nil) || top - 2850.0
      defaults = [
        direction, lower, top, '', existing&.fetch('width', nil) || [1000.0, actual_width].min,
        actual_width, actual_length, existing&.fetch('going', nil) || 250.0,
        existing && existing['target_riser_height'] ? 'Target riser height' : 'Riser count',
        existing&.fetch('risers', nil) || 15, existing&.fetch('target_riser_height', nil) || 180.0
      ]
      labels = [
        'Direction of rise', 'Lower FFL (model mm)', 'Upper FFL (model mm; blank if using overall rise)',
        'Overall rise (mm; blank if using upper FFL)', 'Stair width (mm)', 'Opening clear width (mm)',
        'Opening clear length (mm)', 'Going (mm)', 'Riser sizing method', 'Riser count', 'Target riser height (mm)'
      ]
      lists = [DIRECTIONS.join('|'), '', '', '', '', '', '', '', 'Riser count|Target riser height', '', '']
      values = MeasurementUnits.inputbox(labels, defaults, lists, existing ? 'SBG edit straight stair' : 'SBG straight stair - existing floor void', lengths: [1,2,3,4,5,6,7,10])
      return nil unless values
      keys = %w[direction lower_ffl upper_ffl overall_rise width opening_width opening_length going sizing_method risers target_riser_height]
      keys.zip(values).to_h
    end

    def selected_floor(model)
      floors = model.selection.grep(Sketchup::Group).select { |group| group.get_attribute(D, 'timber_floor_spec') }
      floors = model.entities.grep(Sketchup::Group).select { |group| group.get_attribute(D, 'timber_floor_spec') } if floors.empty?
      raise ArgumentError, 'Select one upper floor with a saved stair void.' unless floors.length == 1
      floors.first
    end

    def start
      model = Sketchup.active_model
      return StairDesignerPrototype.start if ComponentBrowser.active_trace_level(model)
      route = UI.inputbox(['Stair workflow'], ['Manual heights'], ['Manual heights|Existing floor opening'], 'SBG stairs')
      return unless route
      return StairTraceWorkflow.start_manual(model) if route.first == 'Manual heights'
      floor = selected_floor(model)
      values = input_values(floor)
      return unless values
      preview = spec(floor, values)
      return unless UI.messagebox("#{summary(preview)}\n\nCreate this editable stair?", MB_YESNO) == IDYES
      model.select_tool(nil)
      model.selection.clear
      SolidBuildingGroupBuild.with_operation('SBG stair in existing floor void') do |active_model|
        stair = insert(active_model, floor, values)
        active_model.selection.add(stair)
      end
    rescue StandardError => e
      UI.messagebox("SBG stairs: #{e.message}")
    end

    def edit(old)
      saved = JSON.parse(old.get_attribute(D, 'stair_spec_json'))
      return StairTraceWorkflow.edit(old, saved) if %w[trace manual outline].include?(saved['workflow'])
      model = Sketchup.active_model
      floor = model.find_entity_by_persistent_id(saved['host_floor_pid'])
      raise ArgumentError, 'The linked floor was not found; reselect the correct floor before rebuilding the stair.' unless floor && floor.valid?
      values = input_values(floor, saved)
      return unless values
      preview = spec(floor, values)
      return unless UI.messagebox("#{summary(preview)}\n\nReplace only the stair geometry?", MB_YESNO) == IDYES
      UI.start_timer(0.1, false) do
        next unless old.valid? && model == Sketchup.active_model
        begin
          model.select_tool(nil)
          model.selection.clear
          SolidBuildingGroupBuild.with_operation('SBG edit stair in existing floor void') do |active_model|
            replacement = insert(active_model, floor, values, replacing: old)
            unlink_stair_from_floor(floor, old)
            active_model.entities.erase_entities(old)
            active_model.selection.add(replacement)
          end
        rescue StandardError => e
          UI.messagebox("SBG stairs: #{e.message}")
        end
      end
    rescue StandardError => e
      UI.messagebox("SBG stairs: #{e.message}")
    end
  end
end
