# frozen_string_literal: true
require_relative 'manual_trace_policy'
require_relative 'metric_drawing_packet'
require_relative 'imperial_drawing_packet'

module SolidBuildingGroupBuild
  # Imported evidence keeps its engine even when project display units change.
  module DrawingPacket
    extend self
    ENGINE_VERSION = {'metric'=>'reader-1', 'imperial'=>'1'}.freeze

    def engine_for(packet)
      engine = packet.is_a?(Hash) ? packet.dig('import_engine','id') : nil
      engine ||= 'metric'
      raise 'The drawing packet uses an unsupported import engine.' unless ENGINE_VERSION.key?(engine)
      engine
    end

    def compatible?(*packets)
      packets.compact.reject { |packet| packet.empty? }.map { |packet| engine_for(packet) }.uniq.length <= 1
    end

    def placement_review_missing(packet)
      return [] unless packet.is_a?(Hash) && engine_for(packet) == 'imperial'
      Array(packet['required_review']).map(&:to_s).reject(&:empty?).uniq
    end

    def require_placement_review_complete(packet)
      missing = placement_review_missing(packet)
      raise "Drawing placement needs review: #{missing.join('; ')}" unless missing.empty?
    end

    def compatible_engine(*packets)
      engines = packets.compact.reject { |packet| packet.empty? }.map { |packet| engine_for(packet) }.uniq
      raise 'Architectural and survey packets use different import engines. Reimport them with the same project measurement choice.' if engines.length > 1
      engines.first || 'metric'
    end

    def backend_script(name, packet)
      engine = engine_for(packet)
      File.join(__dir__, 'backend', *(engine == 'imperial' ? ['imperial'] : []), name)
    end

    def build(pdf_path, model, packet_kind='architectural', page_overrides=nil, measurement_system:nil, engine:nil, **options)
      selected = engine || measurement_system || 'metric'
      raise 'Choose Metric or Imperial measurements.' unless ENGINE_VERSION.key?(selected)
      if selected == 'metric'
        options.delete(:source_dimension_unit)
        options.delete(:source_level_unit)
      else
        options[:measurement_system] = 'imperial'
      end
      packet=stamp(adapter(selected).build(pdf_path, model, packet_kind, page_overrides, **options), selected)
      # Imperial helpers also reopen this packet from disk. Metric bytes remain
      # owned by the frozen adapter, including legacy files without provenance.
      File.write(packet.fetch('packet_path'),JSON.pretty_generate(packet)) if selected=='imperial'
      packet
    end

    def register_site(architectural, survey, supervisor:nil)
      engine = compatible_engine(architectural, survey)
      require_placement_review_complete(architectural)
      packet = if engine=='imperial' && supervisor
                 adapter(engine).register_site(architectural,survey,supervisor:supervisor)
               else
                 adapter(engine).register_site(architectural,survey)
               end
      stamp(packet, engine)
    end

    def crop_plan_area(packet, area_id, bounds)
      stamp(adapter(engine_for(packet)).crop_plan_area(packet, area_id, bounds), engine_for(packet))
    end

    def prepare_single_alignment(packet)
      stamp(adapter(engine_for(packet)).prepare_single_alignment(packet), engine_for(packet))
    end

    def refine_plan_area(packet, area_id, guide)
      stamp(adapter(engine_for(packet)).refine_plan_area(packet, area_id, guide), engine_for(packet))
    end

    def prepare_trace_handoff(data)
      return data if ManualTracePolicy.plan_only?(data)
      packets = data['drawing_packets'] || {}
      return data unless compatible?(packets['architectural'], packets['survey'])
      engine = compatible_engine(packets['architectural'], packets['survey'])
      adapter(engine).prepare_trace_handoff(data)
    end

    def create_trace_views(model, data)
      require_placement_review_complete(data.dig('drawing_packets','architectural'))
      raise 'Convert the verified registration through Project Setup before creating trace views.' if ManualTracePolicy.pending_conversion?(data)
      if ManualTracePolicy.plan_only?(data)
        engine_for(data.dig('drawing_packets','architectural'))
        return TraceSetup.create_views(model,data,plan_only: true)
      end
      packets = data['drawing_packets'] || {}
      engine = compatible_engine(packets['architectural'], packets['survey'])
      require_placement_review_complete(packets['architectural'])
      adapter(engine).create_trace_views(model, data)
    end

    def render_pdf_page(pdf_path, model, page_number, packet:nil)
      adapter(engine_for(packet)).render_pdf_page(pdf_path, model, page_number)
    end

    private

    def adapter(engine)
      engine == 'imperial' ? ImperialDrawingPacket : MetricDrawingPacket
    end

    def stamp(packet, engine)
      packet['import_engine'] = {'id'=>engine, 'version'=>ENGINE_VERSION.fetch(engine)}
      packet
    end

    def find_python
      MetricDrawingPacket.send(:find_python)
    end
  end
end
