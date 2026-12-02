# frozen_string_literal: true
require_relative 'layer_stack'
module SolidBuildingGroupBuild
  # Construction-only records: placement, outlines, stair voids and levels stay with the existing tools.
  module FloorConstruction
    extend self
    TIMBER_FIELDS = {
      'joist_depth'=>'Joist depth', 'joist_width'=>'Joist width', 'spacing'=>'Joist centres',
      'rim_depth'=>'Perimeter depth', 'rim_width'=>'Perimeter width', 'sheet'=>'Sheet thickness',
      'bearer_depth'=>'Bearer depth', 'bearer_width'=>'Bearer width', 'bearer_spacing'=>'Bearer centres',
      'flange'=>'Generic flange thickness', 'web'=>'Generic web thickness'
    }.freeze
    SLAB_FIELDS = {'topping_mm'=>'Concrete topping','depth_mm'=>'Overall depth', 'edge_mm'=>'Edge beam width',
      'pod_height_mm'=>'Pod height','pod_mm'=>'Pod width / clear beam spacing','rib_mm'=>'Rib / internal beam width',
      'rebate_width_mm'=>'Whole-edge rebate width','rebate_drop_mm'=>'Whole-edge rebate drop',
      'footing_thickness_mm'=>'Strip footing thickness','foundation_width_mm'=>'Foundation masonry width'}.freeze
    TARGETS = {'joists'=>'floor.joists','bearers'=>'floor.bearers','sheeting'=>'floor.sheeting',
      'concrete'=>'floor.concrete','pods'=>'floor.pods','foundation'=>'floor.foundation','fill'=>'floor.fill'}.freeze
    DECKING_FIELDS={'deck_board_width_mm'=>'Deck board width','deck_board_length_mm'=>'Deck stock length',
      'deck_board_gap_mm'=>'Gap between deck boards','deck_end_gap_mm'=>'Deck end gap'}.freeze

    def decking_record?(record)
      record && record['country']=='AU' && record['subgroup'].to_s.downcase.include?('decking') && Array(record['sbg_targets']).include?('floor.sheeting')
    end

    def decking_parameters(record,spec)
      defaults={'deck_board_width_mm'=>record['width'] || 90.0,'deck_board_length_mm'=>5400.0,'deck_board_gap_mm'=>5.0,'deck_end_gap_mm'=>5.0}
      defaults.merge(spec.slice(*DECKING_FIELDS.keys))
    end

    def stack(spec)
      recipe=spec['layer_stack']
      return nil unless recipe
      raise ArgumentError, 'Unsupported floor layer-stack version.' unless recipe.is_a?(Hash) && recipe['version']==LayerStack::VERSION
      timber=spec.key?('joist_depth')
      structure=timber ? spec['joist_depth'].to_f+(spec['type']=='Engineered joist floor' ? 0.0 : spec['bearer_depth'].to_f) : spec['depth_mm'].to_f
      rows=[{'id'=>'structure','core'=>true,'thickness_mm'=>structure}]
      rows<<{'id'=>'sheeting','core'=>true,'thickness_mm'=>spec['sheet'].to_f} if timber
      additions=Marshal.load(Marshal.dump(LayerStack.physical_rows(Array(spec['recorded_floor_layers']))))
      additions.each do |row|
        if row['position']=='within_structure'
          row['infill_of']='structure'
          row['infill_from']='end'
        elsif row.key?('infill_of')
          raise ArgumentError, 'Floor layer infill metadata disagrees with its position.'
        end
        if row['enabled']!=false
          raise ArgumentError, 'Included physical floor layers need a material and positive thickness.' unless Float(row['thickness_mm'])>0 && !row['material_id'].to_s.empty?
        end
      end
      datum={'id'=>'structure','face'=>timber ? 'start' : 'end'}
      raise ArgumentError, 'Use the floor structural datum.' unless recipe['datum']==datum
      core_ids=rows.map{|row|row['id']}
      raise ArgumentError, 'Keep the existing floor core order.' unless recipe.fetch('order').select{|id|core_ids.include?(id)}==core_ids
      LayerStack.resolve(rows+additions,order:recipe.fetch('order'),datum:datum)
    end

    def sheeting_offset(spec)
      layout=stack(spec)
      return 0.0 unless layout
      structure=layout['layers'].fetch('structure')
      layout['layers'].fetch('sheeting')['start_mm']-structure['end_mm']
    end

    def fields(kind, spec)
      if kind.to_s == 'timber'
        keys = TIMBER_FIELDS.keys
        keys -= spec['type']=='Engineered joist floor' ? %w[bearer_depth bearer_width bearer_spacing] : %w[flange web]
        result=keys.to_h { |key| [key,TIMBER_FIELDS.fetch(key)] }
        result.merge!(DECKING_FIELDS) if DECKING_FIELDS.keys.any?{|key|spec.key?(key)}
        result
      else
        keys = spec['type']=='Slab on ground' ? ['topping_mm'] : SLAB_FIELDS.keys
        keys -= ['pod_height_mm'] unless spec['type']=='Waffle pod slab'
        keys -= %w[pod_mm rib_mm] if spec['type']=='Infill slab'
        keys -= ['depth_mm'] if spec['type']=='Waffle pod slab'
        keys -= %w[footing_thickness_mm foundation_width_mm] unless spec['type']=='Infill slab'

        labels=SLAB_FIELDS
        if spec['type']=='Stiffened raft slab'
          labels=SLAB_FIELDS.merge('topping_mm'=>'Slab thickness','depth_mm'=>'Footing depth from slab top',
            'edge_mm'=>'Perimeter footing width','pod_mm'=>'Internal footing clear spacing','rib_mm'=>'Internal footing width')
        end
        if spec['type']=='Infill slab'
          labels=SLAB_FIELDS.merge('topping_mm'=>'Slab thickness','depth_mm'=>'Total depth to strip footing underside',
            'edge_mm'=>'Perimeter foundation band width','footing_thickness_mm'=>'Strip footing thickness',
            'foundation_width_mm'=>'Foundation masonry width')
        end
        keys.to_h { |key| [key,labels.fetch(key)] }
      end
    end

    def roles(kind, spec)
      return %w[joists sheeting] + (spec['type']=='Engineered joist floor' ? [] : ['bearers']) if kind.to_s=='timber'
      ['concrete'] + (spec['type']=='Waffle pod slab' ? ['pods'] : []) + (spec['type']=='Infill slab' ? %w[foundation fill] : [])
    end

    def apply(kind, previous, data)
      raise ArgumentError,'Invalid construction settings.' unless data.is_a?(Hash)
      result=Marshal.load(Marshal.dump(previous))
      editable=fields(kind,previous)
      editable=editable.merge(DECKING_FIELDS) if kind.to_s=='timber'
      editable.each_key do |key|
        next unless data.fetch('dimensions',{}).key?(key)
        value=Float(data['dimensions'][key])
        zero_ok=%w[rebate_width_mm rebate_drop_mm].include?(key)
        raise ArgumentError,"#{key} must be finite and #{zero_ok ? 'non-negative' : 'positive'}." unless value.finite? && (zero_ok ? value>=0 : value>0)
        result[key]=value
      end
      if kind.to_s=='timber'
        if data.key?('decking_enabled')
          raise ArgumentError,'Decking selection must be on or off.' unless [true,false].include?(data['decking_enabled'])
          DECKING_FIELDS.each_key{|key|result.delete(key)} unless data['decking_enabled']
        end
        if data.key?('placement_side')
          side=data['placement_side']
          raise ArgumentError,'Choose a floor build direction.' unless %w[Above Below].include?(side)
          if side!=previous['placement_side'] || !previous.key?('placement_reference_mm')
            base=Float(previous.fetch('bearing_level',0))
            result['placement_reference_mm']=side=='Above' ? base : base+Float(previous.fetch('floor_current_depth_mm'){thickness(kind,previous)})
          end
          result['placement_side']=side
        end
        if data.key?('floor_alignment')
          raise ArgumentError,'Choose a valid floor alignment.' unless %w[auto drawn frame].include?(data['floor_alignment'])
          result['floor_alignment']=data['floor_alignment']
        end
        if data.key?('floor_edge_offset_mm')
          offset=Float(data['floor_edge_offset_mm'])
          raise ArgumentError,'Enter a finite floor edge offset.' unless offset.finite?
          result['floor_edge_offset_mm']=offset
        end
        direction=data.fetch('direction',previous.fetch('direction','Y'))
        raise ArgumentError,'Choose X or Y for the joist direction.' unless %w[X Y].include?(direction)
        result['direction']=direction
        if data.key?('sheet_drawn')
          raise ArgumentError,'Draw sheeting must be on or off.' unless [true,false].include?(data['sheet_drawn'])
          result['sheet_drawn']=data['sheet_drawn']
          result['show_sheet']=true if data['sheet_drawn']
        end
      elsif previous['type']=='Waffle pod slab'
        pod=result.fetch('pod_height_mm',previous['depth_mm'].to_f-previous['topping_mm'].to_f).to_f
        raise ArgumentError,'Pod height must be positive and finite.' unless pod.finite? && pod>0
        result['pod_height_mm']=pod
        result['depth_mm']=pod+result['topping_mm'].to_f
      elsif previous['type']=='Slab on ground'
        result['depth_mm']=result['topping_mm']
      end
      if kind.to_s=='slab' && %w[rebate_width_mm rebate_drop_mm].any?{|key|data.fetch('dimensions',{}).key?(key) && (result[key].to_f-previous[key].to_f).abs>0.000001}
        width=result['rebate_width_mm'].to_f;drop=result['rebate_drop_mm'].to_f
        count=Array(previous['outline_mm']).length
        count=4 if count.zero?
        result['edge_rebates']=(0...count).to_h{|index|[index.to_s,{'width_mm'=>width,'drop_mm'=>drop}]}
        result['local_edge_rebates']=[] if result.key?('local_edge_rebates')
      end
      if kind.to_s=='slab' && data.key?('edge_rebates')
        edges=data['edge_rebates']
        count=Array(previous['outline_mm']).length
        count=4 if count.zero?
        raise ArgumentError,'Invalid step-down edges.' unless edges.is_a?(Hash) && edges.keys.all?{|key|key.to_s.match?(/\A\d+\z/) && key.to_i<count}
        result['edge_rebates']=edges.to_h do |key,edge|
          width=Float(edge.fetch('width_mm'));drop=Float(edge.fetch('drop_mm'))
          raise ArgumentError,'Step-down sizes must be finite and non-negative.' unless width.finite? && drop.finite? && width>=0 && drop>=0
          [key,{'width_mm'=>width,'drop_mm'=>drop}]
        end
      end
      if data.key?('materials')
        raise ArgumentError,'Invalid material choices.' unless data['materials'].is_a?(Hash)
        result['floor_materials']=data['materials'].select{|role,_|roles(kind,previous).include?(role)}.to_h do |role,record|
          raise ArgumentError,'Choose a valid library material.' unless record.is_a?(Hash) && !record['id'].to_s.empty? && !record['name'].to_s.empty?
          [role,record.slice('id','name','preview_image')]
        end
      end
      if data.key?('recorded_layers')
        raise ArgumentError,'Invalid recorded layers.' unless data['recorded_layers'].is_a?(Array)
        result['recorded_floor_layers']=data['recorded_layers'].map do |record|
          raise ArgumentError,'Choose drawn or recorded layer representation.' unless record.is_a?(Hash) && %w[drawn recorded].include?(record.fetch('representation','recorded'))
          raise ArgumentError,'Name the recorded layer.' if record['name'].to_s.strip.empty?
          value=Float(record.fetch('thickness_mm',0))
          raise ArgumentError,'Recorded thickness must be finite and non-negative.' unless value.finite? && value>=0
          position=record.fetch('position','above_structure')
          raise ArgumentError,'Invalid recorded layer position.' unless position.is_a?(String) && !position.empty? && position.length<=100
          enabled=record.fetch('enabled',true)
          raise ArgumentError,'Invalid recorded layer inclusion.' unless [true,false].include?(enabled)
          raise ArgumentError,'Drawn layers need a positive thickness and a library material.' if record['representation']=='drawn' && (value<=0 || record['material_id'].to_s.empty?)
          raise ArgumentError,'Choose above, within or below structure for drawn layers.' if record['representation']=='drawn' && !(%w[above_structure within_structure below_structure].include?(position) || (data['layer_stack'] && kind.to_s=='timber' && position=='before:sheeting'))
          record.slice('id','name','material_id','material_name','preview_image','physical').merge('thickness_mm'=>value,'representation'=>record.fetch('representation','recorded'),'position'=>position,'enabled'=>enabled)
        end
      end
      if data.key?('layer_stack')
        result['layer_stack']=data['layer_stack']
        result.delete('layer_stack') unless data['layer_stack']
      end
      stack(result) if result['layer_stack']
      result
    end

    def frame_walls(model, spec, linked=[])
      return linked unless linked.empty?
      source=spec['floor_source_outline_mm'] || spec['outline_mm']
      return [] unless source
      outline=FloorOutline.validate(source)
      area=FloorOutline.area(outline).abs
      matches=model.entities.grep(Sketchup::Group).filter_map do |wall|
        next unless wall.get_attribute('solid_building_group_build','kind')=='wall'
        if spec['unit_id'] && defined?(BuildingContext)
          next unless BuildingContext.inherited(model,wall)['unit_id']==spec['unit_id']
        end
        outer=SegmentWalls.path(wall,:outer);frame=SegmentWalls.path(wall,:frame_outer)
        next unless [outer,frame].all?{|path|path.length>=4 && path.first.distance(path.last).to_mm<0.01}
        polygons=[outer,frame].map{|path|FloorOutline.validate(path[0...-1].map{|p|[p.x.to_mm,p.y.to_mm]})}
        same=polygons.any? do |polygon|
          overlap=FloorOutline.clip(FloorOutline.triangles(outline),FloorOutline.triangles(polygon)).sum{|part|FloorOutline.area(part).abs}
          (area-overlap).abs<1 && (FloorOutline.area(polygon).abs-area).abs<1
        end
        same ? [wall,polygons.last] : nil
      rescue ArgumentError
        nil
      end
      return [] unless matches.length==1
      spec.merge!('floor_source_outline_mm'=>outline,'floor_frame_outline_mm'=>matches.first.last)
      [matches.first.first]
    end

    def aligned_outline(spec, drawn, walls=[])
      source=spec['floor_source_outline_mm'] || drawn
      requested=spec.fetch('floor_alignment','auto')
      mode=requested
      mode=walls.empty? ? 'drawn' : 'frame' if mode=='auto'
      base=if mode=='frame'
        spec['floor_frame_outline_mm'] || begin
          raise ArgumentError,'Frame alignment needs a linked wall boundary. Choose As drawn for a freehand floor.' if walls.empty?
          SlabStage.timber_support_outline({'outline_mm'=>source,'name'=>'Floor'},walls)
        end
      else
        source
      end
      offset=Float(spec.fetch('floor_edge_offset_mm',0))
      result=offset.zero? ? base : FloorOutline.inset(base,offset)
      spec.merge!('floor_alignment'=>requested,'floor_edge_offset_mm'=>offset,'floor_source_outline_mm'=>source)
      spec['floor_frame_outline_mm']=base if mode=='frame'
      FloorOutline.validate(result)
    end

    def thickness(kind,spec)
      return spec['depth_mm'].to_f if kind.to_s=='slab'
      spec['joist_depth'].to_f+spec['sheet'].to_f+(spec['type']=='Engineered joist floor' ? 0 : spec['bearer_depth'].to_f)
    end

    def preset(kind,spec)
      keys=fields(kind,spec).keys+%w[type direction show_sheet sheet_drawn floor_materials recorded_floor_layers floor_alignment floor_edge_offset_mm layer_stack]
      {'assembly_kind'=>kind.to_s,'construction'=>spec.slice(*keys)}
    end
  end
end
