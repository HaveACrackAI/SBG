# frozen_string_literal: true
module SolidBuildingGroupBuild
  module MaterialRoutes
    extend self
    # Routing uses the asset's declared building element, not its broad source
    # category. Preserve the original record and ID for stable saved selections.
    LAYERS = {
      '19A_BRICKWORK'=>['Masonry', ['wall.external.brick','window.brick_sill']],
      '19C_CLADDING'=>['Cladding', ['wall.external.cladding']],
      '19C_INSULATED_CLADDING'=>['Cladding', ['wall.external.cladding']],
      '17A_FRAME'=>['Framing', ['wall.framing','opening.header']],
      '17_JOIST'=>['Framing', ['floor.joists','floor.bearers']],
      '17_FLOORING'=>['Flooring/Decking', ['floor.sheeting']],
      '29_FLOOR_FINISH'=>['Flooring/Decking', ['floor.finish']],
      '17_FLOOR_TRUSS'=>['Framing', ['floor.trusses']],
      '17_STEEL_BEAMS'=>['Engineering', ['structure.steel_beam']],
      'POST_GROUP'=>['Engineering', ['structure.post']],
      '17B_ROOF_FRAME'=>['Framing', ['roof.framing']],
      '17B_METAL_BATTEN'=>['Framing', ['roof.battens']],
      '17_BATTEN'=>['Framing', ['roof.battens']],
      '17_WALL_BRACING'=>['Framing', ['wall.bracing']],
      '21_ROOF'=>['Roofing', ['roof.covering']],
      '21_FASCIA'=>['Roofing', ['roof.fascia']],
      '21_ROOF_SHEATHING'=>['Roofing', ['roof.sheathing']],
      'Metal Sheeting'=>['Metal Sheeting', ['roof.metal','wall.external.metal']],
      '22_INSULATION'=>['Insulation', ['wall.insulation','roof.insulation']],
      '26_INTERNAL_FINISHES'=>['Internal Finishes', ['wall.internal.lining']],
      '26_CEILING_LINING'=>['Internal Finishes', ['ceiling.lining']],
      '16_REINFORCEMENT'=>['Slabs & Footings', ['concrete.reinforcement']],
      '16_SLAB'=>['Slabs & Footings', ['floor.concrete']],
      '19D_SOLID_WALL'=>['Solid Wall', ['wall.solid']],
      '19D_CONCRETE_WALL'=>['Solid Wall', ['wall.concrete']],
      '19E_STUCCO'=>['Rendering', ['wall.render']]
    }.freeze
    def map(record)
      # Display correction only: retain catalogue identity and source texture.
      # Common clay varies by batch; this is a representative red-brown, not
      # a manufacturer colour specification or an applied surface coating.
      if record['id']=='6f886862-2079-4182-949a-142ee33c110a'
        record=record.merge('display_texture_path'=>LibraryAdapter.path('materials','textures','austral-common-red-brown.png'),
          'texture_width'=>'720mm','texture_height'=>'688mm',
          'display_colour_note'=>'Representative red-brown common clay; batch colour varies',
          'display_colour_source'=>'https://www.bcsands.com.au/building_supplies/bricks/brick_extruded_austral_universal_76_common_pack_400_smooth_wcut_sides')
      end
      route = LAYERS[record['layer']]
      record.merge('source_category'=>record['category'],
        'category'=>route ? route[0] : record['category'],
        'sbg_targets'=>route ? route[1] : [],
        'mapping_status'=>route ? 'metadata_mapped' : 'needs_review')
    end
  end
end
