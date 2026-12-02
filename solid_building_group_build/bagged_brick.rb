# frozen_string_literal: true
module SolidBuildingGroupBuild
  # Bagging is an additive finish: the underlying brick item is retained.
  module BaggedBrick
    extend self
    PREFIX = 'sbg.bagged_brick.'.freeze
    DEFAULT_ID = (PREFIX + 'e4e2d5').freeze
    COMMON_ID = '5edd0b6e-d949-477b-978b-f974235a2ece'.freeze
    FINISH_PREFIX = 'sbg.masonry_finish.'.freeze
    TEXTURE_PREFIX = 'sbg.masonry_texture.'.freeze
    def apply_finish(parameters,base_id,mode,colour,texture_id=nil)
      raise ArgumentError,'Choose None, Bagged or Rendered.' unless %w[None Bagged Rendered].include?(mode)
      p=parameters.dup
      if mode=='None'
        p['external_finish_material_id']=base_id
        return normalize(p)
      end
      base=LibraryAdapter.texture_record(base_id)
      raise ArgumentError,'Choose a brick/masonry product before adding bagging or render.' unless base && !record(base_id) && (base['category'].to_s.match?(/masonry|brick/i) || base['name'].to_s.match?(/brick/i))
      hex=colour.to_s.delete_prefix('#').downcase
      raise ArgumentError,'Choose a valid finish colour.' unless hex.match?(/\A[0-9a-f]{6}\z/)
      p['external_finish_material_id']=FINISH_PREFIX+mode.downcase+'.'+hex+'.'+base_id
      unless texture_id.to_s.empty?
        texture=LibraryAdapter.texture_record(texture_id)
        raise ArgumentError,'Choose a texture from Rendering.' unless texture && texture['category']=='Rendering'
        p['external_finish_material_id']=TEXTURE_PREFIX+JSON.generate([mode,hex,base_id,texture_id]).unpack1('H*')
      end
      normalize(p)
    end
    def record(id)
      if id.to_s.start_with?(TEXTURE_PREFIX)
        payload=id.delete_prefix(TEXTURE_PREFIX)
        return nil unless payload.match?(/\A(?:[0-9a-f]{2})+\z/i)
        mode,hex,base,texture_id=JSON.parse([payload].pack('H*')) rescue []
        return nil unless %w[Bagged Rendered].include?(mode) && hex.to_s.match?(/\A[0-9a-f]{6}\z/i) && base.is_a?(String) && texture_id.is_a?(String) && !texture_id.start_with?(TEXTURE_PREFIX,FINISH_PREFIX,PREFIX)
        texture=LibraryAdapter.texture_record(texture_id)
        return nil unless texture && texture['category']=='Rendering'
        finish=record(FINISH_PREFIX+mode.downcase+'.'+hex+'.'+base)
        return finish.merge('id'=>id,'name'=>"#{mode} — #{texture['name']} #{hex}",
          'texture_path'=>LibraryAdapter.texture_path(texture),'texture_width'=>texture['texture_width'],
          'texture_height'=>texture['texture_height'],'additional_finish_id'=>texture_id,'finish_texture_material_id'=>texture_id)
      end
      if id.to_s.start_with?(FINISH_PREFIX)
        match=id.delete_prefix(FINISH_PREFIX).match(/\A(bagged|rendered)\.([0-9a-f]{6})\.(.+)\z/i)
        return nil unless match
        kind,hex,base=match.captures;kind=kind.downcase
        return {'id'=>id,'name'=>"#{kind.capitalize} brick finish #{hex}",'category'=>'Masonry','brand'=>'SBG',
          'layer'=>'19A_BRICKWORK','texture_width'=>'960mm','texture_height'=>'1032mm',
          'texture_path'=>kind=='bagged' ? LibraryAdapter.path('materials','textures','bagged-brick-neutral.png') : nil,
          'tint_rgb'=>hex.scan(/../).map{|v|v.to_i(16)},'base_material_id'=>base,
          'additional_finish_id'=>kind=='bagged' ? 'sbg.finish.brick_bagging' : 'sbg.finish.brick_render',
          'finish_kind'=>kind=='bagged' ? 'Bagged' : 'Rendered','finish_colour_hex'=>'#'+hex,'finish_unit'=>'m2'}
      end
      hex=id.to_s.delete_prefix(PREFIX)
      return nil unless id.to_s.start_with?(PREFIX) && hex.match?(/\A[0-9a-f]{6}\z/i)
      {'id'=>id,'name'=>'Common brick + bagging','category'=>'Masonry','brand'=>'SBG',
       'layer'=>'19A_BRICKWORK','texture_width'=>'960mm','texture_height'=>'1032mm',
       'texture_path'=>LibraryAdapter.path('materials','textures','bagged-brick-neutral.png'),
       'tint_rgb'=>hex.scan(/../).map{|v|v.to_i(16)},'base_material_id'=>COMMON_ID,
       'additional_finish_id'=>'sbg.finish.brick_bagging','finish_unit'=>'m2'}
    end
    def normalize(parameters)
      p=parameters.dup
      r=record(p['external_finish_material_id'])
      if r
        p['base_masonry_material_id']=r['base_material_id']
        p['additional_finish_id']=r['additional_finish_id']
        p['masonry_finish']=r.fetch('finish_kind','Bagged')
        p['masonry_finish_colour_hex']=r.fetch('finish_colour_hex','#'+r['id'].delete_prefix(PREFIX))
        r['finish_texture_material_id'] ? p['masonry_finish_texture_id']=r['finish_texture_material_id'] : p.delete('masonry_finish_texture_id')
        p['masonry_finish']=='Bagged' ? p['bagging_colour_hex']=p['masonry_finish_colour_hex'] : p.delete('bagging_colour_hex')
        p['costing_components']=[{'material_id'=>r['base_material_id'],'role'=>'brickwork'},
          {'material_id'=>r['additional_finish_id'],'role'=>p['masonry_finish']=='Bagged' ? 'bagging' : 'render','unit'=>'m2',
           'quantity_basis'=>'exposed masonry face area, openings deducted; not solid surface area'}]
      else
        %w[base_masonry_material_id additional_finish_id bagging_colour_hex costing_components masonry_finish_texture_id].each{|k|p.delete(k)}
        p['masonry_finish']='None'
      end
      inner=record(p['internal_masonry_material_id'])
      if inner
        p['internal_masonry_finish']=inner.fetch('finish_kind','Bagged')
        p['internal_masonry_finish_colour_hex']=inner.fetch('finish_colour_hex','#'+inner['id'].delete_prefix(PREFIX))
        inner['finish_texture_material_id'] ? p['internal_masonry_finish_texture_id']=inner['finish_texture_material_id'] : p.delete('internal_masonry_finish_texture_id')
        p['internal_masonry_base_material_id']=inner['base_material_id']
        p['internal_masonry_costing_components']=[{'material_id'=>inner['base_material_id'],'role'=>'brickwork'},
          {'material_id'=>inner['additional_finish_id'],'role'=>p['internal_masonry_finish']=='Bagged' ? 'bagging' : 'render','unit'=>'m2','quantity_basis'=>'opposite masonry face area, openings deducted'}]
      else
        p['internal_masonry_finish']='None' if p.key?('internal_masonry_material_id')
        p.delete('internal_masonry_base_material_id')
        p.delete('internal_masonry_costing_components')
        p.delete('internal_masonry_finish_texture_id')
      end
      p
    end
    def annotate(entity,p)
      p=normalize(p)
      %w[base_masonry_material_id additional_finish_id bagging_colour_hex masonry_finish masonry_finish_colour_hex].each do |key|
        p.key?(key) ? entity.set_attribute('solid_building_group_build',key,p[key]) : entity.delete_attribute('solid_building_group_build',key)
      end
      entity.set_attribute('solid_building_group_build','costing_components_json',JSON.generate(p.fetch('costing_components',[])))
    end
  end
end
