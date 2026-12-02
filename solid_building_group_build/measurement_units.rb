# frozen_string_literal: true
require 'json'

module SolidBuildingGroupBuild
  # User-interface conversions only. Stored SBG dimensions remain millimetres.
  module MeasurementUnits
    extend self
    D = 'solid_building_group_build'

    def system(model = Sketchup.active_model)
      project = JSON.parse(model.get_attribute(D, 'job_info_json', '{}')).fetch('project', {})
      project['measurement_system'] == 'imperial' ? 'imperial' : 'metric'
    rescue JSON::ParserError
      'metric'
    end

    def imperial?(model = Sketchup.active_model)
      system(model) == 'imperial'
    end

    def length_unit_label(model = Sketchup.active_model)
      imperial?(model) ? 'in' : 'mm'
    end

    def parse_length_mm(value, model = Sketchup.active_model)
      text = value.to_s.strip.tr('′″', "'\"")
      raise ArgumentError, 'Enter a valid length.' if text.empty?
      # Native parsing handles mixed feet/inches and fractions. Bare input has
      # an explicit suffix so it never depends on another model's unit settings.
      parse_term = lambda do |term|
        term = term.strip.delete(',').gsub(/(?:feet|foot|ft)\b/i, "'").gsub(/(?:inches|inch|in)\b/i, '"')
        explicit = term.match?(/[a-z'\"]/i)
        term += imperial?(model) ? '"' : 'mm' unless explicit
        result = Sketchup.parse_length(term)
        raise ArgumentError, 'Enter a valid length, such as 1200mm or 3\' 6 1/2".' unless result
        result.to_mm
      end
      # Keep the accepted addition expression without splitting mixed-unit text.
      terms = text.split('+', -1)
      result = terms.sum { |term| parse_term.call(term) }
      raise ArgumentError, 'Length must be finite.' unless result.finite?
      result
    end

    def input_length_mm(value, model = Sketchup.active_model)
      number = Float(value)
      raise ArgumentError, 'Length must be finite.' unless number.finite?
      return format('%.2f', number).sub(/\.?0+\z/, '') unless imperial?(model)
      # inputbox retains the canonical default when this display is unchanged.
      format_length_mm(number, model)
    end

    def format_length_mm(value, model = Sketchup.active_model, precision: 1)
      number = Float(value)
      return "#{number.round(precision)} mm" unless imperial?(model)
      sign = number.negative? ? '-' : ''
      sixteenths = (number.abs / 25.4 * 16).round
      feet, remainder = sixteenths.divmod(192)
      inches, fraction = remainder.divmod(16)
      suffix = if fraction.zero?
                 ''
               else
                 divisor = fraction.gcd(16)
                 " #{fraction / divisor}/#{16 / divisor}"
               end
      "#{sign}#{feet}' #{inches}#{suffix}\""
    end

    def format_area_m2(value, model = Sketchup.active_model)
      imperial?(model) ? "#{(Float(value) / 0.09290304).round(2)} ft²" : "#{Float(value).round(2)} m²"
    end

    def format_volume_m3(value, model = Sketchup.active_model)
      imperial?(model) ? "#{(Float(value) / 0.028316846592).round(3)} ft³" : "#{Float(value).round(3)} m³"
    end

    def apply_model_units(model, selected)
      raise ArgumentError, 'Select Metric or Imperial.' unless %w[metric imperial].include?(selected)
      options = model.options['UnitsOptions']
      format, unit = selected == 'imperial' ? [1, 0] : [0, 2]
      length_changed = options['LengthFormat'] != format || options['LengthUnit'] != unit
      if selected == 'imperial' && length_changed
        options['LengthFormat'] = 1
        options['LengthUnit'] = 0
        options['LengthPrecision'] = 4
      elsif length_changed
        options['LengthFormat'] = 0
        options['LengthUnit'] = 2
        options['LengthPrecision'] = 0
      end
      options['AreaUnit'] = selected == 'imperial' ? 1 : 4
      options['VolumeUnit'] = selected == 'imperial' ? 1 : 4
      # Changing display units must never change snap distances or geometry.
      options['SuppressUnitsDisplay'] = false if length_changed
    end

    def inputbox(prompts, defaults, lists = nil, title = nil, lengths: [], metres: [], areas: [], model: Sketchup.active_model)
      if lists.is_a?(String) && title.nil?
        title, lists = lists, nil
      end
      args = [prompts, defaults]
      args << lists if lists
      args << title if title
      imperial = imperial?(model)
      shown_prompts, shown_defaults = prompts.dup, defaults.dup
      shown_lists = lists&.dup
      indexes = lengths + metres + areas
      indexes.each do |index|
        original = defaults[index]
        shown_prompts[index] = prompts[index].sub(/\([^)]*\bmm\b[^)]*\)|\(m\)|\(m2\)|\(m²\)/, areas.include?(index) ? '(ft²)' : '(in; feet/inches accepted)') if imperial
        conversion = lambda do |entry|
          next '' if entry.to_s.strip.empty?
          if !imperial
            format("%.#{metres.include?(index) ? 3 : 2}f", Float(entry)).sub(/\.?0+\z/, '')
          elsif areas.include?(index)
            format('%.2f', Float(entry) / 0.09290304).sub(/\.?0+\z/, '')
          else
            input_length_mm(Float(entry) * (metres.include?(index) ? 1000 : 1), model)
          end
        end
        shown_defaults[index] = conversion.call(original)
        if shown_lists && !shown_lists[index].to_s.empty?
          shown_lists[index] = shown_lists[index].split('|').map { |entry| conversion.call(entry) }.join('|')
        end
      end
      args = [shown_prompts, shown_defaults]
      args << shown_lists if shown_lists
      args << title if title
      result = UI.inputbox(*args)
      return unless result
      indexes.each do |index|
        # Unedited values retain their exact canonical value, without rounding.
        if result[index].to_s == shown_defaults[index].to_s
          result[index] = defaults[index]
        elsif result[index].to_s.strip.empty?
          result[index] = ''
        elsif areas.include?(index)
          result[index] = Float(result[index]) * (imperial ? 0.09290304 : 1)
        else
          text = result[index].to_s
          if !imperial && metres.include?(index)
            text = text.split('+', -1).map { |term| term.match?(/[a-z'\"]/i) ? term : term + 'm' }.join('+')
          end
          result[index] = parse_length_mm(text, model) / (metres.include?(index) ? 1000 : 1)
        end
      end
      result
    rescue ArgumentError, TypeError => error
      UI.messagebox("Invalid measurement: #{error.message}")
      nil
    end
  end
end
