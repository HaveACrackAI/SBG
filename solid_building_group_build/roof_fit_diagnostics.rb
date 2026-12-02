# frozen_string_literal: true

module SolidBuildingGroupBuild
  # Nominal member-envelope review only; intentional joints need separate detailing.
  module RoofFitDiagnostics
    extend self

    def assess(name, tops, bottom)
      return nil if tops.empty? || !bottom
      # Tilted bottom chords need a same-location section analysis.
      return nil if (Float(bottom[:points][0][2]) - Float(bottom[:points][1][2])).abs > 0.001
      bottom_top = bottom[:points].map { |p| Float(p[2]) }.max + Float(bottom[:depth]) / 2.0
      gaps = tops.map do |chord|
        first, second = chord[:points]
        run = Math.hypot(second[0] - first[0], second[1] - first[1])
        return nil if run <= 0.0
        slope = (second[2] - first[2]) / run
        # Plumb-section envelope, also the nominal vertical section of a sloping
        # standard extrusion away from its perpendicular end-cut region.
        half_vertical = Float(chord[:depth]) * Math.sqrt(1.0 + slope * slope) / 2.0
        [first[2], second[2]].max - half_vertical - bottom_top
      end
      gap = gaps.min
      { 'name' => name, 'peak_gap_mm' => gap, 'envelope_warning' => gap < 0.0,
        'top_depths_mm' => tops.map { |chord| Float(chord[:depth]) }.uniq,
        'bottom_depth_mm' => Float(bottom[:depth]), 'relative_lift_to_zero_gap_mm' => [-gap, 0.0].max }
    end

    def report(rows, skipped, candidates)
      { 'version' => 1, 'assessment' => 'nominal_peak_chord_envelopes_only',
        'connections' => 'unverified', 'candidate_count' => candidates,
        'assessed_count' => rows.length, 'unassessed_count' => candidates - rows.length,
        'warning_count' => rows.count { |row| row['envelope_warning'] },
        'minimum_peak_gap_mm' => rows.map { |row| row['peak_gap_mm'] }.min,
        'rows' => rows, 'skipped_depth_guards' => skipped }
    end

    def summary(report, generation: false)
      unless report.is_a?(Hash) && report['version'] == 1
        return generation ? '' : 'Fit assessment unavailable; connections unverified.'
      end
      peak_skips = report.fetch('skipped_depth_guards', []).select do |row|
        %w[common_peak_depth truncated_peak_depth reentrant_peak_depth].include?(row['guard'])
      end
      return '' if generation && peak_skips.empty?
      assessed = report.fetch('assessed_count', 0)
      warnings = report.fetch('warning_count', 0)
      skipped = report.fetch('skipped_depth_guards', []).length
      gap = report['minimum_peak_gap_mm']
      text = "Fit: #{assessed} truss peak envelopes assessed"
      text += "; minimum nominal gap #{format('%.1f', gap)} mm" if gap
      if warnings > 0
        worst = report.fetch('rows', []).select { |row| row['envelope_warning'] }.min_by { |row| row['peak_gap_mm'] }
        text += "; #{warnings} envelope warning(s) — review joint detailing"
        text += "; #{worst['name']}: nominal overlap #{format('%.1f', -worst['peak_gap_mm'])} mm" if worst
      end
      text += '; consider increasing the pitch to provide more depth, or review the heel/section with the designer' unless peak_skips.empty?
      if skipped > 0
        text += "; #{skipped} depth-guard skip(s)"
        guard = peak_skips.first || report['skipped_depth_guards'].first
        if guard['available_mm'] && guard['required_mm']
          text += "; #{guard['name']}: #{guard['guard'].tr('_', ' ')} #{format('%.1f', guard['available_mm'])} mm, requires #{format('%.1f', guard['required_mm'])} mm"
        end
      end
      text += "; #{report['unassessed_count']} unassessed" if report.fetch('unassessed_count', 0) > 0
      text += '; trimmed regions unassessed' if report['trimmed_regions_unassessed']
      text + '. Connections unverified; no pitch or members changed.'
    end
  end
end
