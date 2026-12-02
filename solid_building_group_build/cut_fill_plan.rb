# frozen_string_literal: true
require_relative 'measurement_units'
require 'json'

module SolidBuildingGroupBuild
  # Quantities compare the saved surfaces; generating this plan never restamps terrain.
  module CutFillPlan
    extend self
    D = 'solid_building_group_build'
    TAG = 'SB_SITE_CUT_FILL_PLAN'

    def surfaces(group)
      transform = group.transformation
      group.entities.grep(Sketchup::Face).flat_map do |face|
        mesh = face.mesh(0)
        mesh.polygons.filter_map do |indices|
          points = indices.map { |i| mesh.point_at(i.abs).transform(transform) }
          next unless points.length == 3
          points = points.map { |p| [p.x.to_mm, p.y.to_mm, p.z.to_mm] }
          xy = points.map { |p| p.first(2) }
          next if FloorOutline.area(xy).abs < 0.01 # vertical risers have no plan area
          points.reverse! if FloorOutline.area(xy) < 0
          xy = points.map { |p| p.first(2) }
          plane = Geom.fit_plane_to_points(points)
          { polygon: xy, plane: plane, bounds: FloorOutline.bounds(xy) }
        end
      end
    end

    def height(plane, point)
      -(plane[0] * point[0] + plane[1] * point[1] + plane[3]) / plane[2]
    end

    def positive_part(poly, delta, sign)
      out = []
      poly.each_index do |i|
        p = poly[i]; q = poly[(i + 1) % poly.length]
        a = delta.call(p) * sign; b = delta.call(q) * sign
        out << p if a >= 0
        if (a >= 0) != (b >= 0)
          t = a / (a - b)
          out << [p[0] + t * (q[0] - p[0]), p[1] + t * (q[1] - p[1])]
        end
      end
      FloorOutline.clean(out)
    end

    def compare(existing, proposed)
      pieces = { cut: [], fill: [] }
      proposed.each do |p|
        covered = 0.0
        existing.each do |e|
          a = p[:bounds]; b = e[:bounds]
          next if a[2] < b[0] || b[2] < a[0] || a[3] < b[1] || b[3] < a[1]
          poly = FloorOutline.intersection(p[:polygon], e[:polygon])
          next if poly.length < 3
          covered += FloorOutline.area(poly).abs
          delta = ->(point) { height(p[:plane], point) - height(e[:plane], point) }
          { cut: -1, fill: 1 }.each do |kind, sign|
            part = positive_part(poly, delta, sign)
            next if part.length < 3 || FloorOutline.area(part).abs < 0.01
            volume = FloorOutline.triangles(part).sum do |triangle|
              FloorOutline.area(triangle).abs * triangle.sum { |v| delta.call(v) * sign } / 3.0
            end / 1_000_000_000.0
            next if volume < 0.000001
            pieces[kind] << { polygon: part, volume: volume }
          end
        end
        expected = FloorOutline.area(p[:polygon]).abs
        raise 'Terrain coverage overlaps or is incomplete; cut/fill quantities need review.' if (covered - expected).abs > [1.0, expected * 0.00001].max
      end
      pieces
    end

    def inside?(point, polygon)
      hit = false
      polygon.each_index do |i|
        a = polygon[i]; b = polygon[(i + 1) % polygon.length]
        return true if FloorOutline.on_segment?(a, b, point)
        if (a[1] > point[1]) != (b[1] > point[1])
          hit = !hit if point[0] < (b[0] - a[0]) * (point[1] - a[1]) / (b[1] - a[1]) + a[0]
        end
      end
      hit
    end

    def centre(poly)
      [poly.sum(&:first) / poly.length, poly.sum(&:last) / poly.length]
    end

    def sections(pieces)
      loops = FloorOutline.union_loops(pieces.map { |p| p[:polygon] }).select { |p| FloorOutline.area(p) > 0.01 }
      loops.map do |boundary|
        members = pieces.select { |p| inside?(centre(p[:polygon]), boundary) }
        next if members.empty?
        largest = members.max_by { |p| FloorOutline.area(p[:polygon]).abs }
        candidate = centre(boundary)
        label = members.any? { |p| inside?(candidate, p[:polygon]) } ? candidate : centre(largest[:polygon])
        { boundary: boundary, volume: members.sum { |p| p[:volume] }, label: label }
      end.compact.tap do |result|
        raise 'Cut/fill section totals do not reconcile; review terrain topology.' if (result.sum { |r| r[:volume] } - pieces.sum { |p| p[:volume] }).abs > 0.00001
      end
    end

    def build(model = Sketchup.active_model)
      raise 'Exit group editing before generating the Cut and Fill plan.' if model.active_path
      roots = model.entities.grep(Sketchup::Group)
      existing = roots.find { |g| g.layer.name == 'SB_SITE_TERRAIN' }
      proposed = roots.find { |g| g.layer.name == 'SB_SITE_PROPOSED_TERRAIN' }
      raise 'Both surveyed and proposed terrain are required for a Cut and Fill plan.' unless existing && proposed
      pieces = compare(surfaces(existing), surfaces(proposed))
      regions = pieces.transform_values { |p| sections(p) }
      model.start_operation('Generate Cut and Fill plan', true)
      begin
        old = roots.select { |g| g.get_attribute(D, 'kind') == 'cut_fill_plan' }
        tag = model.layers[TAG] || model.layers.add(TAG)
        group = model.entities.add_group
        group.name = 'SBG Cut and Fill Quantities'
        group.layer = tag
        group.set_attribute(D, 'kind', 'cut_fill_plan')
        z = [existing.bounds.max.z, proposed.bounds.max.z].max + 100.mm
        regions.each do |kind, areas|
          areas.each_with_index do |area, i|
            p = area[:label]
            volume = MeasurementUnits.imperial?(model) ? MeasurementUnits.format_volume_m3(area[:volume],model) : "#{format('%.2f', area[:volume])} m³"
            group.entities.add_text("#{kind.to_s.capitalize} #{i + 1}: #{volume}", [p[0].mm, p[1].mm, z + 10.mm])
          end
        end
        totals = pieces.transform_values { |p| p.sum { |v| v[:volume] } }
        group.entities.grep(Sketchup::Edge).each do |edge|
          edge.hidden = true if edge.faces.length == 2 && edge.faces[0].material == edge.faces[1].material
        end
        cut = MeasurementUnits.imperial?(model) ? MeasurementUnits.format_volume_m3(totals[:cut],model) : "#{format('%.2f', totals[:cut])} m³"
        fill = MeasurementUnits.imperial?(model) ? MeasurementUnits.format_volume_m3(totals[:fill],model) : "#{format('%.2f', totals[:fill])} m³"
        group.entities.add_text("MODELLED EARTHWORKS — Cut #{cut} | Fill #{fill}\nSaved terrain comparison; excludes bulking and compaction factors.", [existing.bounds.min.x, existing.bounds.max.y + 1200.mm, z + 10.mm])
        group.set_attribute(D, 'cut_fill_quantities_json', { totals_m3: totals, sections: regions, existing_pid: existing.persistent_id, proposed_pid: proposed.persistent_id }.to_json)
        page = model.pages.find { |p| p.get_attribute(D, 'scene_key') == 'cut_fill' }
        page ||= model.pages.add('Cut and Fill Plan')
        page.set_attribute(D, 'scene_key', 'cut_fill')
        page.description = 'Modelled cut and fill volumes in cubic metres, comparing saved surveyed and proposed terrain. Refresh after terrain changes.'
        model.layers.each { |layer| page.set_visibility(layer, [TAG, 'SB_SITE_BOUNDARY', 'SB_SITE_PROPOSED_TERRAIN'].include?(layer.name) || layer.name == 'Layer0') }
        model.entities.each do |entity|
          next unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          page.set_drawingelement_visibility(entity, entity == group || entity == proposed || entity.layer.name == 'SB_SITE_BOUNDARY')
        end
        centre = existing.bounds.center
        previous_camera = model.active_view.camera
        camera = Sketchup::Camera.new([centre.x, centre.y, existing.bounds.max.z + 100_000.mm], centre, [0, 1, 0], false)
        camera.height = [existing.bounds.height, existing.bounds.width].max * 1.15
        model.active_view.camera = camera
        page.update(PAGE_USE_CAMERA)
        model.active_view.camera = previous_camera
        model.pages.each do |other|
          next if other == page
          other.set_visibility(tag, false)
          other.set_drawingelement_visibility(group, false)
        end
        model.entities.erase_entities(old) unless old.empty?
        model.commit_operation
        { totals_m3: totals, cut_sections: regions[:cut].length, fill_sections: regions[:fill].length }
      rescue StandardError
        model.abort_operation
        raise
      end
    end
  end
end
