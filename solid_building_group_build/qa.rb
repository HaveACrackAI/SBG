# frozen_string_literal: true
require_relative 'measurement_units'

module SolidBuildingGroupBuild
  module QA
    extend self

    def build_groups(model)
      model.entities.grep(Sketchup::Group).select { |group| group.get_attribute(Generators::DICTIONARY, 'kind') }
    end

    def audit(model)
      groups = build_groups(model)
      duplicates = groups.group_by do |group|
        [group.get_attribute(Generators::DICTIONARY, 'kind'), group.bounds.min.to_a.map(&:round), group.bounds.max.to_a.map(&:round)]
      end.values.select { |items| items.length > 1 }
      report = ["Solid Building Group Build QA — #{Time.now.strftime('%d %b %Y %H:%M')}", "", "Objects: #{groups.length}"]
      report << "Duplicate Solid Building Group objects: #{duplicates.length}"
      duplicates.each { |items| report << "  - #{items.map(&:name).join(' / ')}" }
      walls = groups.select { |group| group.get_attribute(Generators::DICTIONARY, 'kind') == 'wall' }
      windows = groups.select { |group| group.get_attribute(Generators::DICTIONARY, 'kind') == 'window' }
      required_layers = ['SB Wall Layer - Framing', 'SB Wall Layer - Sarking', 'SB Wall Layer - Insulation']
      report << "Walls checked: #{walls.length}"
      walls.each do |wall|
        layer_names = wall.entities.grep(Sketchup::Group).map(&:name)
        missing = required_layers - layer_names
        report << "  - #{wall.name}: missing #{missing.join(', ')}" unless missing.empty?
        report << "  - #{wall.name}: external face is not defined" if wall.get_attribute(Generators::DICTIONARY, 'external_side').to_s.empty?
        openings = Generators.wall_openings(wall)
        linked_windows = windows.count { |window| Generators.host_wall_for(model,window) == wall }
        report << "  - #{wall.name}: #{openings.length} opening record(s), #{linked_windows} linked window object(s)"
        report << "  - #{wall.name}: opening/component mismatch" unless openings.length == linked_windows
      end
      report << ''
      report << 'This QA checks Solid Building Group Build objects only. It does not certify structural, NCC, BASIX, planning or engineering compliance.'
      model.set_attribute(Generators::DICTIONARY, 'last_qa_report', report.join("\n"))
      UI.messagebox(report.join("\n"))
    end

    def build_list(model)
      groups = build_groups(model)
      imperial = MeasurementUnits.imperial?(model)
      lines = ['Solid Building Group Build list', "Kind,Profile,Count,Volume #{imperial ? 'ft3' : 'm3'}"]
      groups.group_by { |g| [g.get_attribute(Generators::DICTIONARY, 'kind'), g.get_attribute(Generators::DICTIONARY, 'profile')] }.each do |(kind, profile), items|
        # SketchUp's native volume is cubic inches, independent of display units.
        cubic_inches = items.sum { |g| g.volume.to_f }
        volume = imperial ? cubic_inches / 1728.0 : cubic_inches * 0.0254**3
        lines << [kind, profile, items.length, format('%.3f', volume)].join(',')
      end
      model.set_attribute(Generators::DICTIONARY, 'build_list_csv', lines.join("\n"))
      UI.messagebox(lines.join("\n"))
    end
  end
end
