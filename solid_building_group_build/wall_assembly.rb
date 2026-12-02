# frozen_string_literal: true
require_relative 'layer_stack'

module SolidBuildingGroupBuild
  # Translates the editor specification into existing generator slots. Extra
  # records never imply geometry that the generator cannot actually construct.
  module WallAssembly
    extend self

    def copy(value)
      Marshal.load(Marshal.dump(value))
    end

    def stack(parameters, layers: nil, profile_spec: nil)
      recipe=parameters['layer_stack']
      return nil unless recipe
      raise ArgumentError, 'Unsupported wall layer-stack version.' unless recipe.is_a?(Hash) && recipe['version']==LayerStack::VERSION
      rows=copy(layers || layers_for(parameters.reject{|key,_|key=='layer_stack'},profile_spec:profile_spec))
      rows=LayerStack.physical_rows(rows)
      core_ids=rows.select{|row|row['core']}.map{|row|row['id']}
      raise ArgumentError, 'Keep the existing wall core order.' unless recipe.fetch('order').select{|id|core_ids.include?(id)}==core_ids
      expected_datum=parameters['construction_type']=='masonry' ? {'id'=>'masonry_0','face'=>'start'} : {'id'=>'frame','face'=>'start'}
      raise ArgumentError, 'Use the wall structural datum.' unless recipe['datum']==expected_datum
      rows.each do |row|
        infill=row['position']=='within_frame'
        raise ArgumentError, 'Layer infill metadata disagrees with its position.' if row.key?('infill_of') && (!infill || row['infill_of']!='frame')
        row['infill_of']='frame' if infill
        if !row['core'] && row['enabled']!=false
          raise ArgumentError, 'Included physical layers need a material and positive thickness.' unless Float(row['thickness_mm'])>0 && !row['material_id'].to_s.empty?
        end
      end
      LayerStack.resolve(rows,order:recipe.fetch('order'),datum:recipe.fetch('datum'))
    end

    def depth(parameters, role)
      result=stack(parameters)
      return nil unless result
      return 0.0 if role==:outer
      return result['thickness_mm'] if role==:inner
      key,face=case role
      when :finish_outer then [parameters['construction_type']=='masonry' ? 'masonry_0' : 'finish','start']
      when :finish then [parameters['construction_type']=='masonry' ? 'masonry_0' : 'finish','end']
      when :frame_outer then parameters['construction_type']=='masonry' ? (result['layers'].key?('masonry_1') ? ['masonry_1','start'] : ['masonry_0','end']) : ['frame','start']
      when :frame_inner then [parameters['construction_type']=='masonry' ? (result['layers'].key?('masonry_1') ? 'masonry_1' : 'masonry_0') : 'frame','end']
      when :lining_outer then ['lining','start']
      when :lining_inner then ['lining','end']
      else
        raise ArgumentError, 'Unknown layer face.' unless role.is_a?(Array) && role.length==2 && %w[start end].include?(role.last.to_s)
        [role.first,role.last.to_s]
      end
      bounds=result['layers'].fetch(key)
      bounds.fetch(face+'_mm')-result['start_mm']
    end

    def profile(parameters, base)
      if parameters['layer_stack']
        result=stack(parameters,profile_spec:base)
        original=profile(parameters.reject{|key,_|key=='layer_stack'},base)
        return original.merge(thickness:result['thickness_mm'].respond_to?(:mm) ? result['thickness_mm'].mm : result['thickness_mm'])
      end
      unless base[:masonry_leaves_mm] && parameters['masonry_leaf_depths_mm']
        total=parameters['overall_thickness_mm']
        return base unless total
        total=Float(total)
        raise ArgumentError,'Wall thickness must be positive and finite.' unless total.finite? && total>0
        return base.merge(thickness:total.respond_to?(:mm) ? total.mm : total)
      end
      sizes=parameters['masonry_leaf_depths_mm']
      raise ArgumentError,'Masonry leaf count must match the selected construction.' unless sizes.is_a?(Array) && sizes.length==base[:masonry_leaves_mm].length
      sizes=sizes.map{|size|Float(size)}
      cavity=Float(parameters.fetch('masonry_cavity_mm',base[:cavity_mm]))
      raise ArgumentError,'Masonry leaves must be positive finite sizes.' unless sizes.all?{|size|size.finite? && size>0}
      raise ArgumentError,'Masonry cavity must be finite and nonnegative.' unless cavity.finite? && cavity>=0
      total=sizes.sum+(sizes.length>1 ? cavity : 0)
      base.merge(masonry_leaves_mm:sizes,cavity_mm:cavity,thickness:total.respond_to?(:mm) ? total.mm : total)
    end

    def layers_for(parameters, profile_spec: nil)
      p = parameters
      spec = profile(p,profile_spec || Catalogue.walls.fetch(p.fetch('profile_name')))
      rows = []
      add = lambda do |id, role, thickness, prefix = nil, enabled = true, position = nil|
        rows << {'id'=>id, 'role'=>role, 'name'=>role.capitalize, 'core'=>true, 'enabled'=>enabled,
                 'thickness_mm'=>thickness.to_f, 'representation'=>(p['profile_name'].to_s.match?(/brick veneer/i) && %w[membrane insulation].include?(role) ? 'recorded' : 'drawn'),
                 'position'=>position || 'outside_to_inside',
                 'material_id'=>prefix && p["#{prefix}_material_id"],
                 'material_name'=>prefix && p["#{prefix}_material_name"]}
      end
      if spec[:masonry_leaves_mm]
        spec[:masonry_leaves_mm].each_with_index do |size, i|
          add.call("masonry_#{i}", 'masonry', size, i.zero? ? 'external_finish' : 'internal_masonry')
          add.call('cavity', 'cavity', spec[:cavity_mm]) if i.zero? && spec[:masonry_leaves_mm].length > 1
        end
      else
        add.call('finish', 'finish', p['external_finish_mm'], 'external_finish')
        add.call('cavity', 'cavity', p['external_cavity_mm'])
        add.call('membrane', 'membrane', p.fetch('membrane_depth_mm',0), 'sarking_or_membrane', p.fetch('sarking_enabled', true), 'outside_face_of_frame')
        add.call('frame', 'frame', p['stud_depth_mm'], 'stud')
        add.call('insulation', 'insulation', p.fetch('insulation_depth_mm',0), 'insulation', p.fetch('insulation_enabled', true), 'within_frame')
        add.call('lining', 'lining', p['internal_lining_mm'], 'internal_lining')
      end
      stored = p['assembly_layers']
      if stored.is_a?(Array) && stored.all? { |r| r.is_a?(Hash) }
        rows.each do |row|
          saved = stored.find { |r| r['core'] && r['id'] == row['id'] }
          row['representation'] = saved['representation'] if saved && %w[drawn recorded].include?(saved['representation'])
        end
        rows += copy(stored.reject { |r| r['core'] })
      end
      rows
    end

    def validate!(parameters, layers:, components: {}, profile_spec: nil, optional_lining: false)
      raise ArgumentError, 'Layers must be an array.' unless layers.is_a?(Array)
      expected = layers_for(parameters.reject{|key,_|key=='layer_stack'}, profile_spec: profile_spec).select { |r| r['core'] }
      raise ArgumentError, 'Each layer needs a unique ID.' unless layers.all? { |r| r.is_a?(Hash) && !r['id'].to_s.empty? } && layers.map { |r| r['id'] }.uniq.length == layers.length
      core = layers.select { |r| r['core'] }
      raise ArgumentError, 'Preset layers cannot be removed or reordered.' unless core.map { |r| r['id'] } == expected.map { |r| r['id'] }
      layers.each do |row|
        raise ArgumentError, 'Layer thickness must be finite and nonnegative.' unless Float(row['thickness_mm']).finite? && Float(row['thickness_mm']) >= 0
        raise ArgumentError, 'Choose drawn or recorded representation.' unless %w[drawn recorded].include?(row['representation'])
        raise ArgumentError, 'Layer inclusion must be true or false.' unless [true, false].include?(row['enabled'])
        if row['core']
          old = expected.find { |r| r['id'] == row['id'] }
          raise ArgumentError, 'Preset layer role and position are fixed.' unless old && row['role'] == old['role'] && row['position'] == old['position']
          if %w[masonry cavity].include?(row['role']) && parameters['construction_type'] == 'masonry'
            raise ArgumentError, 'Masonry leaves must remain included and have positive thickness.' unless row['enabled'] && (row['role']=='cavity' || row['thickness_mm'].to_f>0)
          end
          if %w[finish frame lining].include?(row['role']) && !row['enabled'] && !(optional_lining && row['role'] == 'lining')
            raise ArgumentError, 'Select a suitable construction profile before removing a core solid layer.'
          end
          if row['role']=='membrane' && row['representation']=='drawn' && row['enabled'] && row['thickness_mm'].to_f>parameters['external_cavity_mm'].to_f
            raise ArgumentError, 'Reserve space for the drawn membrane in the external cavity, or keep it recorded.'
          end
          if row['role']=='insulation' && row['thickness_mm'].to_f>parameters['stud_depth_mm'].to_f
            raise ArgumentError, 'Insulation must fit within the frame depth.'
          end
        else
          raise ArgumentError, 'Drawn layers need a name, positive thickness and library material.' if row['representation']=='drawn' && (row['name'].to_s.strip.empty? || row['thickness_mm'].to_f<=0 || row['material_id'].to_s.empty?)
          raise ArgumentError, 'Choose a supported position for the drawn layer.' if row['representation']=='drawn' && !(%w[outside_finish inside_lining outside_face_of_frame within_frame inside_face_of_frame].include?(row['position']) || (parameters['layer_stack'] && expected.any?{|core|row['position']=='before:'+core['id']}))
          raise ArgumentError, 'Choose a position for the added layer.' if row['position'].to_s.strip.empty?
          if !parameters['layer_stack'] && row['representation']=='drawn' && row['position']=='outside_face_of_frame' && row['thickness_mm'].to_f>parameters['external_cavity_mm'].to_f
            raise ArgumentError, 'That layer overlaps the existing finish. Replace the finish layer or choose outside finish.'
          end
          if !parameters['layer_stack'] && row['representation']=='drawn' && row['position']=='inside_face_of_frame' && parameters['internal_lining_mm'].to_f>0
            raise ArgumentError, 'That layer overlaps the existing lining. Replace the lining layer or choose inside lining.'
          end
        end
      end
      raise ArgumentError, 'Components must be a record.' unless components.is_a?(Hash)
      true
    end

    def apply(parameters, layers:, components: {}, profile_spec: nil, optional_lining: false)
      validate!(parameters, layers: layers, components: components, profile_spec: profile_spec, optional_lining: optional_lining)
      p = copy(parameters)
      slots = {'finish'=>['external_finish_mm','external_finish'], 'cavity'=>['external_cavity_mm',nil],
               'frame'=>['stud_depth_mm','stud'], 'lining'=>['internal_lining_mm','internal_lining'],
               'membrane'=>[nil,'sarking_or_membrane'], 'insulation'=>[nil,'insulation'],
               'masonry_0'=>[nil,'external_finish'], 'masonry_1'=>[nil,'internal_masonry']}
      layers.select { |r| r['core'] }.each do |row|
        thickness, prefix = slots.fetch(row['id'])
        depth_key={'insulation'=>'insulation_depth_mm','membrane'=>'membrane_depth_mm'}[row['id']]
        p[depth_key]=row['thickness_mm'].to_f if depth_key && (row['thickness_mm'].to_f!=parameters.fetch(depth_key,0).to_f || parameters.key?(depth_key))
        p[thickness] = row['enabled'] ? row['thickness_mm'].to_f : 0 if thickness && p['construction_type'] != 'masonry'
        # Existing material selectors own the authoritative generator slots.
        p['sarking_enabled'] = row['enabled'] if row['id'] == 'membrane' && (p.key?('sarking_enabled') || row['enabled'] != true)
        p['insulation_enabled'] = row['enabled'] if row['id'] == 'insulation' && (p.key?('insulation_enabled') || row['enabled'] != true)
        if %w[membrane insulation].include?(row['id']) && !row['material_id'].to_s.empty?
          p["#{prefix}_material_id"] = row['material_id']
          p["#{prefix}_material_name"] = row['material_name'] if row.key?('material_name') && !row['material_name'].nil?
        end
      end
      # Keep original parameters byte-for-byte equivalent on a no-op edit.
      baseline = layers_for(parameters.reject{|key,_|key=='layer_stack'}, profile_spec: profile_spec)
      if p['construction_type'] != 'masonry' && %w[external_finish_mm external_cavity_mm stud_depth_mm internal_lining_mm].any? { |key| p[key] != parameters[key] }
        p['overall_thickness_mm'] = %w[external_finish_mm external_cavity_mm stud_depth_mm internal_lining_mm].sum { |key| p[key].to_f }
      end
      masonry=layers.select{|row|row['core'] && row['role']=='masonry'}
      masonry_changed=layers.any?{|row|row['core'] && %w[masonry cavity].include?(row['role']) && row['thickness_mm'].to_f!=baseline.find{|old|old['id']==row['id']}['thickness_mm'].to_f}
      if !masonry.empty? && masonry_changed
        p['masonry_leaf_depths_mm']=masonry.map{|row|row['thickness_mm'].to_f}
        p['masonry_cavity_mm']=layers.find{|row|row['core'] && row['role']=='cavity'}.to_h.fetch('thickness_mm',0).to_f
        p['overall_thickness_mm']=p['masonry_leaf_depths_mm'].sum+p['masonry_cavity_mm']
        p['external_finish_mm']=p['masonry_leaf_depths_mm'].first
      end
      p['assembly_layers'] = copy(layers) if layers != baseline || parameters.key?('assembly_layers')
      # Lintels remain owned by individual openings; these are specification only.
      p['assembly_components'] = copy(components) unless components.empty?
      p['overall_thickness_mm']=stack(p,layers:layers,profile_spec:profile_spec)['thickness_mm'] if p['layer_stack']
      p
    end
  end
end
