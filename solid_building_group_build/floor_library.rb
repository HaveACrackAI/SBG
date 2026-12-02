# frozen_string_literal: true
require 'json'
require_relative 'floor_construction'
require_relative 'project_library'
module SolidBuildingGroupBuild
  module FloorLibrary
    extend self
    TAG_ROLES={'SB_FLOOR_RIM'=>'joists','SB_FLOOR_JOISTS'=>'joists','SB_FLOOR_BLOCKING'=>'joists',
      'SB_FLOOR_OPENING_TRIMMERS'=>'joists','SB_FLOOR_BEARERS'=>'bearers','SB_FLOOR_SHEETING'=>'sheeting',
      'SB_SLAB_TOPPING'=>'concrete','SB_SLAB_RIBS'=>'concrete','SB_SLAB_EDGE_BEAMS'=>'concrete',
      'SB_SLAB_STRIP_FOOTINGS'=>'concrete','SB_SLAB_PODS'=>'pods','SB_SLAB_FOUNDATION_WALLS'=>'foundation','SB_SLAB_FILL'=>'fill'}.freeze

    def show(kind:,spec:,defaults_editor:false,&callback)
      return yield(spec) unless %w[timber slab].include?(kind.to_s)
      # Balcony waterproofing and finish allowances keep their existing dedicated workflow.
      return yield(spec) if spec['type']=='Balcony bearer and joist'
      model=Sketchup.active_model
      snapshot=Marshal.load(Marshal.dump(spec))
      sheet=LibraryAdapter.texture_record(snapshot.dig('floor_materials','sheeting','id')) if snapshot.dig('floor_materials','sheeting','id')
      snapshot.merge!(FloorConstruction.decking_parameters(sheet,snapshot)) if kind.to_s=='timber' && FloorConstruction.decking_record?(sheet)
      snapshot['pod_height_mm'] ||= snapshot['depth_mm'].to_f-snapshot['topping_mm'].to_f if kind.to_s=='slab' && snapshot['type']=='Waffle pod slab'
      if kind.to_s=='slab' && snapshot['edge_rebates'] && snapshot['edge_rebates'].values.uniq.length==1
        edge=snapshot['edge_rebates'].values.first
        snapshot['rebate_width_mm']=edge['width_mm'];snapshot['rebate_drop_mm']=edge['drop_mm'] if edge
      end
      if kind.to_s=='timber'
        snapshot['floor_alignment'] ||= 'auto'
        FloorConstruction.frame_walls(model,snapshot) if snapshot['outline_mm'] && snapshot['floor_alignment']!='drawn'
      end

      unit_system=MeasurementUnits.system(model)
      context=BuildingContext.current(model) if defined?(BuildingContext)
      scene=model.pages.selected_page
      @dialog&.close
      dialog=UI::HtmlDialog.new(dialog_title:'SBG Floor construction',preferences_key:'SBGFloorConstruction',width:900,height:780,resizable:true,scrollable:true,style:UI::HtmlDialog::STYLE_DIALOG)
      @dialog=dialog
      dialog.set_file(File.join(__dir__,'ui','floor_library.html'))
      send_config=proc do |current|
        presets=ProjectLibrary.request('list_presets').select{|row|s=row['specification']||{};s['assembly_kind']==kind.to_s && s.dig('construction','type')==snapshot['type']}
        decking=ProjectLibrary.browse_records.select{|row|FloorConstruction.decking_record?(row)}.to_h{|row|[row['id'],FloorConstruction.decking_parameters(row,{})]}
        retained_ids=[current.dig('floor_materials','sheeting','id')]+presets.map{|preset|preset.dig('specification','construction','floor_materials','sheeting','id')}
        retained_ids.compact.uniq.each do |identity|
          selected=LibraryAdapter.texture_record(identity)
          decking[selected['id']]=FloorConstruction.decking_parameters(selected,{}) if FloorConstruction.decking_record?(selected)
        end
        dialog.execute_script("window.receiveFloorConstruction(#{ProjectLibrary.javascript({kind:kind.to_s,spec:current,defaults_editor:defaults_editor,fields:FloorConstruction.fields(kind,current),roles:FloorConstruction.roles(kind,current),decking_fields:FloorConstruction::DECKING_FIELDS,decking_products:decking,us_catalogue:LibraryAdapter.us_residential?(model),presets:presets,material_previews:ProjectLibrary.ui_records.to_h{|row|[row['id'],row['preview_image']]},unit:MeasurementUnits.length_unit_label(model),display_dimensions:FloorConstruction.fields(kind,current).keys.to_h{|key|[key,MeasurementUnits.input_length_mm(current.fetch(key,0),model)]}})})")
      end
      dialog.add_action_callback('loadFloorConstruction') do |_|
        send_config.call(snapshot)
      rescue StandardError=>error
        dialog.execute_script("window.floorError(#{ProjectLibrary.javascript(error.message)})")
      end
      dialog.add_action_callback('chooseFloorMaterial') do |_,role|
        finish = LibraryAdapter.us_residential?(model) && role.is_a?(String) && role.start_with?('finish:')
        role = 'recorded:' + role.delete_prefix('finish:') if finish
        additional=role.is_a?(String) && role.start_with?('recorded:') && role.length.between?(10,150)
        raise ArgumentError,'Unknown floor layer.' unless additional || FloorConstruction.roles(kind,snapshot).include?(role)
        framing=%w[joists bearers].include?(role)
        target = FloorConstruction::TARGETS.fetch(role) unless additional || framing
        selection = proc do |record|
          display=ProjectLibrary.ui_records.find{|row|row['id']==record['id']} || record
          dialog.execute_script("window.receiveFloorMaterial(#{ProjectLibrary.javascript(role)},#{ProjectLibrary.javascript(display)})")
        end
        if finish
          ProjectLibrary.show(target:'floor.finish', category:'Flooring/Decking', &selection)
        else
          ProjectLibrary.choose(target:target, category:framing ? 'Framing' : (role=='pods' ? 'Slabs & Footings' : nil), &selection)
        end
      rescue StandardError=>error
        dialog.execute_script("window.floorError(#{ProjectLibrary.javascript(error.message)})")
      end
      dialog.add_action_callback('saveFloorPreset') do |_,payload|
        begin
          data=JSON.parse(payload);name=data.fetch('name').to_s.strip
          raise ArgumentError,'Name your preset.' if name.empty?
          configured=FloorConstruction.apply(kind,snapshot,parse_dimensions(data,model,unit_system))
          ProjectLibrary.request('save_preset','record'=>{'name'=>name,'category'=>'floor','specification'=>FloorConstruction.preset(kind,configured)})
          send_config.call(configured)
        rescue StandardError=>error
          dialog.execute_script("window.floorError(#{ProjectLibrary.javascript(error.message)})")
        end
      end
      dialog.add_action_callback('applyFloorConstruction') do |_,payload|
        begin
          raise ArgumentError,'Return to the same model outside group editing.' unless Sketchup.active_model==model && !model.active_path
          raise ArgumentError,'Return to the floor level and dwelling where construction was opened.' unless model.pages.selected_page==scene && (!defined?(BuildingContext) || BuildingContext.current(model)==context)
          configured=FloorConstruction.apply(kind,snapshot,parse_dimensions(JSON.parse(payload),model,unit_system))
          TimberFloor.validate_joist_fit(configured) if kind.to_s=='timber'
          callback.call(configured)
          dialog.close
        rescue StandardError=>error
          dialog.execute_script("window.floorError(#{ProjectLibrary.javascript(error.message)})")
        end
      end
      dialog.add_action_callback('cancelFloorConstruction'){|_|dialog.close}
      dialog.show
      dialog
    end

    def parse_dimensions(data,model,unit_system)
      raise ArgumentError,'The project units changed. Reopen floor construction.' unless MeasurementUnits.system(model)==unit_system
      data['dimensions']=data.fetch('dimensions',{}).transform_values{|value|MeasurementUnits.parse_length_mm(value,model)}
      data['edge_rebates']=data['edge_rebates'].transform_values{|edge|edge.transform_values{|value|MeasurementUnits.parse_length_mm(value,model)}} if data.key?('edge_rebates')
      data['floor_edge_offset_mm']=MeasurementUnits.parse_length_mm(data['floor_edge_offset'],model) if data.key?('floor_edge_offset')
      data['recorded_layers']=Array(data['recorded_layers']).map do |record|
        record.merge('thickness_mm'=>MeasurementUnits.parse_length_mm(record.fetch('thickness_mm',0),model))
      end if data.key?('recorded_layers')
      data
    end

    def build_added_layers(model,group,spec)
      return build_ordered_layers(model,group,spec) if spec['layer_stack']
      rows=Array(spec['recorded_floor_layers']).select{|row|row['enabled']!=false && row['representation']=='drawn'}
      return if rows.empty?
      require_relative 'layer_sections'
      outline=spec['outline_mm'] || FloorOutline.rect(spec['footprint'] || spec.fetch('footprint_mm')[0,4])
      parts=FloorOutline.triangles(FloorOutline.validate(outline))
      holes=Array(spec['stair_openings']).map{|record|TimberFloor.opening_outline(record)}
      parts=FloorOutline.subtract(parts,holes.flat_map{|hole|FloorOutline.triangles(hole)})
      bottom=group.bounds.min.z.to_mm
      top=group.get_attribute('solid_building_group_build','floor_top_mm') || spec.fetch('top_mm')
      within_top=Float(top)-(spec.key?('sheet') ? spec['sheet'].to_f : spec.fetch('topping_mm',0).to_f)
      cursors={'above_structure'=>Float(top),'below_structure'=>bottom,'within_structure'=>within_top}
      original=group.entities.grep(Sketchup::Group)
      rows.each do |row|
        depth=Float(row.fetch('thickness_mm'))
        raise ArgumentError,'Drawn layer thickness must be positive and finite.' unless depth.finite? && depth>0
        position=row.fetch('position')
        raise ArgumentError,'Unknown drawn floor layer position.' unless cursors.key?(position)
        raise ArgumentError,'Choose a library material for the drawn layer.' if row['material_id'].to_s.empty?
        a=cursors.fetch(position);b=a+(position=='above_structure' ? depth : -depth);low,high=[a,b].minmax
        raise ArgumentError,'Within-structure layers exceed the existing floor depth.' if position=='within_structure' && low<bottom-0.01
        material=Catalogue.library_material(model,row['material_id'],row['material_name'].to_s.empty? ? row['name'] : row['material_name'],[190,185,170])
        intervals=position=='within_structure' ? LayerSections.intervals(original,low,high) : [[low,high]]
        generated=0
        intervals.each_with_index do |(lo,hi),index|
          remaining=position=='within_structure' ? FloorOutline.subtract(parts,LayerSections.at(original,(lo+hi)/2)) : parts
          g=build_surface(group,"#{row['name']} #{index+1}",remaining,lo,hi,material,row,spec)
          next unless g
          generated+=1
          g.set_attribute('solid_building_group_build','assembly_layer_id',row['id'] || row['name'])
          g.set_attribute('solid_building_group_build','material_id',row['material_id'])
          g.set_attribute('solid_building_group_build','layer_position',position)
        end
        raise ArgumentError,'No clear space remains for that floor layer. Replace the occupied layer or choose another position.' if generated.zero?
        cursors[position]=b
      end
      group.set_attribute('solid_building_group_build','finished_surface_mm',cursors['above_structure'])
    end

    def build_ordered_layers(model,group,spec)
      require_relative 'layer_sections'
      layout=FloorConstruction.stack(spec)
      outline=spec['outline_mm'] || FloorOutline.rect(spec['footprint'] || spec.fetch('footprint_mm')[0,4])
      parts=FloorOutline.triangles(FloorOutline.validate(outline))
      holes=Array(spec['stair_openings']).map{|record|TimberFloor.opening_outline(record)}
      parts=FloorOutline.subtract(parts,holes.flat_map{|hole|FloorOutline.triangles(hole)})
      timber=spec.key?('joist_depth')
      origin=Float(timber ? spec.fetch('bearing_level') : spec.fetch('top_mm'))
      native_top=group.get_attribute('solid_building_group_build','floor_top_mm')
      group.set_attribute('solid_building_group_build','floor_structure_top_mm',native_top) if timber
      original=group.entities.grep(Sketchup::Group)
      Array(spec['recorded_floor_layers']).reject{|row|row['physical']==false}.each do |row|
        bounds=layout['layers'].fetch(row['id'])
        next unless bounds['drawn']
        low=origin+bounds['start_mm'];high=origin+bounds['end_mm']
        material=Catalogue.library_material(model,row['material_id'],row['material_name'].to_s.empty? ? row['name'] : row['material_name'],[190,185,170])
        infill=row['position']=='within_structure'
        intervals=infill ? LayerSections.intervals(original,low,high) : [[low,high]]
        generated=0
        intervals.each do |lo,hi|
          clear=infill ? FloorOutline.subtract(parts,LayerSections.at(original,(lo+hi)/2)) : parts
          child=build_surface(group,row['name'],clear,lo,hi,material,row,spec)
          next unless child
          child.set_attribute('solid_building_group_build','assembly_layer_id',row['id'])
          child.set_attribute('solid_building_group_build','material_id',row['material_id'])
          generated+=1
        end
        raise ArgumentError, 'No clear space remains for that floor infill.' if generated.zero?
      end
      group.set_attribute('solid_building_group_build','floor_top_mm',origin+layout['layers']['sheeting']['end_mm']) if timber
      group.set_attribute('solid_building_group_build','finished_surface_mm',origin+layout['end_mm'])
      group
    end

    def build_surface(group,name,parts,low,high,material,row,spec,layout: nil)
      record=LibraryAdapter.texture_record(row['material_id'])
      record=record.merge(layout) if record && layout
      return FloorOutline.solid(group,name,'SB_FLOOR_SHEETING',parts,low,high,material) unless record && record.key?('deck_board_gap_mm')
      return nil if parts.empty?
      raise ArgumentError,'Deck boards must be above the structure.' unless row['position']=='above_structure'
      width,length,gap,end_gap=%w[board_width_mm board_length_mm deck_board_gap_mm deck_end_gap_mm].map{|key|Float(record.fetch(key))}
      raise ArgumentError,'Deck board dimensions and gaps must be positive and finite.' unless [width,length,gap,end_gap].all?{|v|v.finite? && v>0}
      x0,x1=parts.flatten(1).map(&:first).minmax;y0,y1=parts.flatten(1).map(&:last).minmax
      across=spec['direction']!='X'
      a0,a1=across ? [x0,x1] : [y0,y1];b0,b1=across ? [y0,y1] : [x0,x1]
      supports=[]
      if spec['spacing'].to_f>0 && spec['joist_width'].to_f>0
        support=a0+spec['rim_width'].to_f+spec['joist_width'].to_f/2
        while support<a1-spec['rim_width'].to_f;supports<<support;support+=spec['spacing'].to_f;end
      end
      raise ArgumentError,'Too many deck boards for this footprint.' if ((a1-a0)/length+1)*((b1-b0)/(width+gap)+1)>20_000
      parent=group.entities.add_group;parent.name=name;TagStandard.container(parent)
      count=0;b=b0
      while b<b1-0.01
        a=a0
        while a<a1-0.01
          finish_a=[a+length,a1].min;finish_b=[b+width,b1].min
          if finish_a<a1 && !supports.empty?
            joint=supports.select{|v|v>a+end_gap && v<=finish_a+end_gap/2}.max
            raise ArgumentError,'No joist supports the deck board end within its stock length.' unless joint
            finish_a=joint-end_gap/2
          end
          rect=across ? [a,b,finish_a,finish_b] : [b,a,finish_b,finish_a]
          clipped=FloorOutline.clip(parts,[FloorOutline.rect(rect)])
          child=clipped.empty? ? nil : FloorOutline.solid(parent,"#{name} board #{count+1}",'SB_FLOOR_SHEETING',clipped,low,high,material)
          if child
            count+=1
            {'kind'=>'deck_board','material_id'=>row['material_id'],'stock_length_mm'=>length,'board_width_mm'=>width,'side_gap_mm'=>gap,'end_gap_mm'=>end_gap}.each{|key,value|child.set_attribute('solid_building_group_build',key,value)}
          end
          a=finish_a+end_gap
        end
        b+=width+gap
      end
      parent.set_attribute('solid_building_group_build','deck_board_count',count)
      parent
    end

    # Called only on newly generated floor groups; outlines, cuts, tags and structure are untouched.
    def apply_materials(model,group,spec)
      records=spec.fetch('floor_materials',{})
      resolved={}
      visit=proc do |parent,inherited_role=nil|
        parent.entities.each do |entity|
          if entity.is_a?(Sketchup::Group)
            role=TAG_ROLES[entity.layer.name] || inherited_role
            visit.call(entity,role)
          elsif entity.is_a?(Sketchup::Face) && records[inherited_role]
            record=records[inherited_role]
            material=resolved[inherited_role] ||= Catalogue.library_material(model,record['id'],record['name'],[180,175,165])
            entity.material=material;entity.back_material=material
            parent.set_attribute('solid_building_group_build','material_id',record['id'])
          end
        end
      end
      visit.call(group)
      build_added_layers(model,group,spec)
      group
    end
  end
end
