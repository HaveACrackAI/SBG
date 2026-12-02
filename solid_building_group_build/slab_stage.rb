# frozen_string_literal: true
require_relative 'measurement_units'
require 'json'
require_relative 'floor_outline'

module SolidBuildingGroupBuild
  # Review-first slab workflow. These groups are only coloured footprint
  # records; no concrete or wall geometry is changed until Generate is chosen.
  module SlabStage
    extend self
    D='solid_building_group_build'
    KIND='slab_footprint'

    def start(type)
      model=Sketchup.active_model
      raise ArgumentError,'Exit group editing before drawing slab footprints.' if model.active_path
      level=active_level(model)
      pending=records(model,level['id'])
      if pending.empty?
        draw(type,level)
      else
        choice=UI.inputbox(['Slab footprint action'],['Draw another slab area'],['Draw another slab area|Generate Floor Slabs|Keep footprints and finish later'],'SBG slab footprints')
        return unless choice
        case choice.first
        when 'Draw another slab area' then draw_next(level,type)
        when 'Generate Floor Slabs' then generate(type,level,pending)
        end
      end
    rescue ArgumentError=>e
      UI.messagebox(e.message)
    end

    def active_level(model, require_unit: true)
      setup=JSON.parse(model.get_attribute(D,'trace_setup_json','{}'))
      levels=Array(setup['levels'])
      raise ArgumentError,'Project levels are not set up.' if levels.empty?
      page=model.pages.selected_page&.name.to_s.downcase
      level=levels.find{|item|page.include?(item['name'].to_s.downcase)}
      level ||= levels.find{|item|page.include?(item['id'].to_s.tr('-',' '))}
      raise ArgumentError,'Open the matching SBG Trace level before drawing its slab footprints.' unless level
      if defined?(BuildingContext)
        context=BuildingContext.current(model,require_unit:require_unit)
        level=BuildingContext.level(model,level,context&.fetch('unit_id',nil) || 'all')
      end
      level.merge('rl_mm'=>Float(level.fetch('rl_mm')))
    rescue JSON::ParserError,KeyError,TypeError
      raise ArgumentError,'Project level data is invalid.'
    end

    def records(model,level_id=nil)
      model.entities.grep(Sketchup::Group).filter_map do |group|
        next unless group.valid? && group.get_attribute(D,'kind')==KIND
        spec=JSON.parse(group.get_attribute(D,'slab_footprint_spec_json','{}')) rescue nil
        next unless spec && (!level_id || spec['level_id']==level_id)
        next if defined?(BuildingContext) && !BuildingContext.matches?(model,group,spec)
        [group,spec]
      end
    end

    # Generated floors remain useful trace references after their temporary
    # review groups have been consumed. Read their saved construction outline
    # so Trace Layers can still show and pick the completed floor area.
    def display_records(model,level_id)
      reviewed=records(model,level_id)

      setup=JSON.parse(model.get_attribute(D,'trace_setup_json','{}')) rescue {}
      level=Array(setup['levels']).find{|item|item['id'].to_s==level_id.to_s}
      return reviewed unless level
      level=level.merge('rl_mm'=>Float(level.fetch('rl_mm')))
      generated=model.entities.grep(Sketchup::Group).filter_map do |group|
        kind=group.get_attribute(D,'kind').to_s
        next unless %w[slab floor].include?(kind)
        # Assembly metadata identifies floors; standard containers may be
        # untagged or use a model-level tag rather than an SB_ assembly tag.
        spec=if kind=='slab'
          JSON.parse(group.get_attribute(D,'slab_spec_json','{}')) rescue nil
        else
          JSON.parse(group.get_attribute(D,'timber_floor_spec','{}')) rescue nil
        end
        next unless spec && Array(spec['outline_mm']).length>=3
        saved_level=group.get_attribute(D,'level_id').to_s
        saved_level=spec['level_id'].to_s if saved_level.empty?
        top=kind=='slab' ? spec['top_mm'].to_f : group.get_attribute(D,'floor_top_mm',level['rl_mm']).to_f
        if kind=='floor' && spec['sill_level'] && spec['sheet_drop']
          top=spec['sill_level'].to_f-spec['sheet_drop'].to_f+spec['tile'].to_f+spec['adhesive'].to_f
        end
        # Older generated Ground slabs predate level stamping. Their top is
        # still tied to the closest project datum, which identifies the level
        # without changing the saved assembly.
        if saved_level.empty?
          setup=JSON.parse(model.get_attribute(D,'trace_setup_json','{}')) rescue {}
          nearest=Array(setup['levels']).min_by{|item|(item['rl_mm'].to_f-top).abs}
          saved_level=nearest && nearest['id'].to_s
        end
        next unless saved_level==level_id.to_s
        selected=TraceViewModes.active_unit(model) if defined?(TraceViewModes) && TraceViewModes.trace_scene?(model.pages.selected_page)
        next if selected && selected!='all' && TraceViewModes.visibility_unit(model,group)!=selected
        display={
          'name'=>group.name.to_s.sub(/^SB\s+/,'').sub(/\s+—\s+shaped footprint$/,''),
          'level_id'=>level_id,
          'top_mm'=>top,
          'relative_top_mm'=>top-level['rl_mm'].to_f,
          'outline_mm'=>spec['outline_mm'].map do |x,y|
            point=Geom::Point3d.new(x.mm,y.mm,top.mm).transform(group.transformation)
            [point.x.to_mm,point.y.to_mm]
          end,
          'status'=>'generated'
        }
        [group,display]
      end
      generated.reject! do |_group,spec|
        reviewed.any? { |_review_group,review| review['outline_mm']==spec['outline_mm'] && (review['top_mm'].to_f-spec['top_mm'].to_f).abs<0.01 }
      end
      generated+reviewed
    end

    def pick(x,y,view)
      return nil unless defined?(TraceViewModes) &&
                        TraceViewModes.trace_scene?(view.model.pages.selected_page) &&
                        TraceViewModes.mode(view.model) == 'slabs'
      level=active_level(view.model,require_unit:false) rescue nil
      return nil unless level
      display_records(view.model,level['id']).reverse.find do |_group,spec|
        polygon=spec['outline_mm'].map do |px,py|
          point=view.screen_coords(Geom::Point3d.new(px.mm,py.mm,(spec['top_mm'].to_f+2).mm))
          [point.x.to_f,point.y.to_f]
        end
        screen_contains?(polygon,[x.to_f,y.to_f])
      end&.first
    end

    def screen_contains?(polygon,point)
      inside=false;j=polygon.length-1
      polygon.each_with_index do |a,i|
        b=polygon[j]
        inside=!inside if (a[1]>point[1])!=(b[1]>point[1]) && point[0]<(b[0]-a[0])*(point[1]-a[1])/(b[1]-a[1])+a[0]
        j=i
      end
      inside
    end

    def draw(type,level,construction_kind='slab')
      count=records(Sketchup.active_model,level['id']).length+1
      values=MeasurementUnits.inputbox(['Slab area name',"Top relative to #{level['name']} (mm)"],[count==1 ? 'Main slab' : "Slab area #{count}",0],'SBG slab footprint', lengths: [1])
      return unless values
      name=values[0].to_s.strip;offset=Float(values[1])
      raise ArgumentError,'Enter a slab area name.' if name.empty?
      raise ArgumentError,'Enter a valid relative slab level.' unless offset.finite?
      model=Sketchup.active_model
      kind=construction_kind.to_s=='timber' ? :timber : :slab
      callback=proc do |outline,_picked_z|
        FloorInput.construction_spec(kind,type) do |configured|
          next unless Sketchup.active_model==model && active_level(model)['id']==level['id']
          create_preview(model,outline,type,level,name,offset,construction_kind,construction_spec:configured.first)
        end
      end
      model.select_tool(FloorInput::Draw.new(:slab,type,callback))
    end

    def draw_next(level,current_type='Waffle pod slab',current_kind='slab')
      default=current_kind.to_s=='timber' ? TimberFloor.display_type(current_type) : current_type
      assembly=FloorInput.choose_assembly(default,allow_ceiling:false)
      return unless assembly
      kind,type=assembly
      draw(type,level,kind.to_s)
    end

    def create_preview(model,outline,type,level,name,offset,construction_kind='slab',prompt_next:true,construction_spec:nil)
      polygon=FloorOutline.validate(outline);top=level['rl_mm']+offset
      group=nil
      SolidBuildingGroupBuild.with_operation('SBG add slab footprint') do |m|
        group=m.entities.add_group;group.name="SBG Slab Footprint — #{name}"
        tag_name="SBG_SLAB_FOOTPRINTS_#{level['id'].to_s.upcase.tr('-','_')}"
        group.layer=m.layers[tag_name] || m.layers.add(tag_name)
        material=m.materials['SBG Slab Footprint Cyan'] || m.materials.add('SBG Slab Footprint Cyan')
        material.color=Sketchup::Color.new(0,190,220);material.alpha=0.28
        face=group.entities.add_face(polygon.map{|x,y|Geom::Point3d.new(x.mm,y.mm,(top+2).mm)})
        raise ArgumentError,'The slab footprint could not form a closed area.' unless face
        face.material=material;face.back_material=material
        spec={'schema'=>1,'name'=>name,'type'=>type,'construction_kind'=>construction_kind.to_s,'level_id'=>level['id'],'level_name'=>level['name'],
          'level_rl_mm'=>level['rl_mm'],'unit_id'=>level['unit_id'],'relative_top_mm'=>offset,'top_mm'=>top,'outline_mm'=>polygon,'status'=>'review'}
        spec['construction_spec']=construction_spec if construction_spec
        group.set_attribute(D,'kind',KIND)
        group.set_attribute(D,'slab_footprint_spec_json',spec.to_json)
        m.selection.clear;m.selection.add(group)
      end
      SlabFootprintOverlayInstaller.install(model)
      model.active_view.invalidate
      return group unless prompt_next
      next_action=UI.inputbox(['Next'],['Draw another slab area'],['Draw another slab area|Keep footprints and finish later'],'SBG slab footprints')
      draw_next(level,type,construction_kind) if next_action && next_action.first=='Draw another slab area'
    rescue ArgumentError=>e
      UI.messagebox(e.message)
    end

    def edit(group)
      spec=JSON.parse(group.get_attribute(D,'slab_footprint_spec_json','{}'))
      action=UI.inputbox(['Action'],['Edit floor area'],['Edit floor area|Create selected slab|Generate Floor Slabs'],'SBG floor footprint')
      return unless action
      return create_selected(group) if action.first=='Create selected slab'
      if action.first=='Generate Floor Slabs'
        level=active_level(Sketchup.active_model);return generate(spec['type'],level,records(Sketchup.active_model,level['id']))
      end
      values=MeasurementUnits.inputbox(['Floor area name',"Top relative to #{spec['level_name']} (mm)"],[spec['name'],spec['relative_top_mm']],'SBG floor footprint', lengths: [1])
      return unless values
      name=values[0].to_s.strip;offset=Float(values[1]);raise ArgumentError,'Enter a slab area name.' if name.empty?
      default=if spec['construction_kind']=='timber'
        spec['type']==TimberFloor::TYPES[1] ? 'Bearers and joists' : 'Cassette floor system'
      else
        spec['type']
      end
      assembly=FloorInput.choose_assembly(default,allow_ceiling:false);return unless assembly
      FloorInput.construction_spec(*assembly) do |configured|
        construction,_thickness=configured
        raise ArgumentError,'The selected footprint is no longer available.' unless group.valid?
        replace_preview(group,spec.merge('name'=>name,'relative_top_mm'=>offset,'top_mm'=>spec['level_rl_mm'].to_f+offset,
          'construction_kind'=>assembly.first.to_s,'type'=>construction['type'],'construction_spec'=>construction))
      end
    rescue ArgumentError,JSON::ParserError=>e
      UI.messagebox(e.message)
    end

    def replace_preview(group,spec)
      outline=FloorOutline.validate(spec['outline_mm']);top=Float(spec['top_mm']);model=Sketchup.active_model
      SolidBuildingGroupBuild.with_operation('SBG edit slab footprint') do
        group.entities.clear!;face=group.entities.add_face(outline.map{|x,y|Geom::Point3d.new(x.mm,y.mm,(top+2).mm)})
        raise ArgumentError,'The slab footprint could not form a closed area.' unless face
        material=model.materials['SBG Slab Footprint Cyan'];face.material=material;face.back_material=material
        spec=spec.merge('outline_mm'=>outline);group.name="SBG Slab Footprint — #{spec['name']}";group.set_attribute(D,'slab_footprint_spec_json',spec.to_json);group.hidden=false
      end
      model.active_view.invalidate
    end

    def create_selected(group)
      model=Sketchup.active_model
      raise ArgumentError,'Choose a reviewed slab footprint.' unless group&.valid? && group.get_attribute(D,'kind')==KIND
      spec=JSON.parse(group.get_attribute(D,'slab_footprint_spec_json','{}'))
      level=active_level(model)
      raise ArgumentError,'Open the footprint\'s matching SBG Trace level.' unless spec['level_id']==level['id']
      generate(spec['type'],level,[[group,spec]],update_walls:false,update_brick_finish:true)
    end

    def generate(type,level,pending,update_walls:true,update_brick_finish:false,show_result:true)
      model=Sketchup.active_model
      original=pending.map{|group,_|[group,group.get_attribute(D,'slab_footprint_spec_json')]}
      scene=model.pages.selected_page
      revised=[]
      build=proc do |references=nil|
        raise ArgumentError,'The reviewed floor areas changed. Start generation again.' unless model==Sketchup.active_model && original.all?{|group,json|group.valid? && group.get_attribute(D,'slab_footprint_spec_json')==json}
        raise ArgumentError,'Return to the reviewed floor level outside group editing.' unless !model.active_path && model.pages.selected_page==scene && active_level(model)['id']==level['id']
        generate_configured(type,level,revised,update_walls:update_walls,update_brick_finish:update_brick_finish,show_result:show_result,wall_references_mm:references)
      end
      configure_next=proc do |index|
        if index==pending.length
          if update_walls && revised.map{|_,record|record['top_mm'].to_f}.uniq.length>1
            choose_wall_height_reference(model,level,revised.map(&:last),&build)
          else
            build.call
          end
        else
          group,record=pending[index]
          kind=record['construction_kind']=='timber' ? :timber : :slab
          steps=if kind==:slab
            update_walls ? edge_rebates_for(record,pending.map(&:last)+generated_neighbours(model,level),level_walls(model,level)) : record['outline_mm'].each_index.to_h{|i|[i.to_s,{'width_mm'=>0.0,'drop_mm'=>0.0}]}
          end
          if record['construction_spec'] && update_walls
            revised<<[group,record]
            configure_next.call(index+1)
          elsif record['construction_spec']
            existing=record['construction_spec']
            existing=existing.merge('edge_rebates'=>existing.fetch('edge_rebates',steps)) if steps
            FloorLibrary.show(kind:kind,spec:existing) do |construction|
              revised<<[group,record.merge('construction_spec'=>construction)]
              configure_next.call(index+1)
            end
          else
            FloorInput.construction_spec(kind,record['type'],step_defaults:steps) do |construction,_thickness|
              revised<<[group,record.merge('construction_spec'=>construction)]
              configure_next.call(index+1)
            end
          end
        end
      end
      configure_next.call(0)
    end

    def choose_wall_height_reference(model,level,specs,&build)
      datum=JSON.parse(model.get_attribute(D,'project_datum_json','{}'))['model_z_zero_rl_m']
      display=->(mm){datum ? format('RL %.3f m',datum.to_f+mm/1000.0) : MeasurementUnits.format_length_mm(mm,model)}
      tops=level_walls(model,level).flat_map do |wall|
        SegmentWalls.path(wall,:outer)[0...-1].each_with_index.map do |point,index|
          parameters=SegmentWalls.parameters(wall,index)
          point.z.to_mm+parameters.fetch('pre_slab_wall_height_mm',parameters['wall_height_mm']).to_f
        end
      end
      rows=specs.map do |spec|
        top=spec['top_mm'].to_f
        elevations=tops.empty? ? [] : [tops.min,tops.max].uniq.map{|height|display.call(height+top-level['rl_mm'].to_f)}
        {'name'=>spec['name'],'slab'=>display.call(top),'wall_top'=>elevations.join(' to ')}
      end
      data=JSON.generate(rows).gsub('<','\\u003c')
      default=specs.each_index.max_by{|i|specs[i]['top_mm'].to_f}
      dialog=UI::HtmlDialog.new(dialog_title:'Generate Floor Slabs',width:620,height:420,resizable:true,style:UI::HtmlDialog::STYLE_DIALOG)
      dialog.add_action_callback('generateSlabs') do |_,payload|
        choice=JSON.parse(payload)
        reference=choice.fetch('reference')
        common=choice.fetch('common')
        unless reference.is_a?(Integer) && reference.between?(0,specs.length-1) &&
               common.is_a?(Array) && common.length==specs.length && common.all?{|item|item==true || item==false}
          raise ArgumentError,'Choose a valid wall-height reference.'
        end
        references=specs.each_index.map{|i|specs[common[i] ? reference : i]['top_mm'].to_f}
        dialog.close if build.call(references)
      rescue ArgumentError,JSON::ParserError,KeyError=>error
        dialog.execute_script("showError(#{JSON.generate(error.message)})")
      ensure
        dialog.execute_script('enableGenerate()') if dialog.visible?
      end
      dialog.add_action_callback('cancelSlabs'){|_|dialog.close}
      dialog.set_html(<<~HTML)
        <!doctype html><html lang="en"><meta charset="utf-8">
        <style>
          body{font:15px system-ui,sans-serif;margin:24px;color:#172b3a}
          label{display:block;font-weight:600}select{margin-top:6px;width:100%;padding:7px}
          table{width:100%;border-collapse:collapse;margin:16px 0}
          th,td{text-align:left;padding:8px;border-bottom:1px solid #dce3e8}
          footer{display:flex;justify-content:flex-end;gap:8px}button{padding:7px 12px}
          #error{color:#9f2222}
        </style>
        <label>Measure common wall height from <select id="reference"></select></label>
        <table><thead><tr><th>Slab</th><th>Use common wall top</th><th>Wall top</th></tr></thead><tbody id="rows"></tbody></table>
        <p id="error" role="alert"></p>
        <footer><button id="cancel">Cancel</button><button id="generate">Generate #{specs.length} slabs</button></footer>
        <script>
          const data=#{data};
          const reference=document.getElementById('reference'), rows=document.getElementById('rows');
          const generate=document.getElementById('generate'), error=document.getElementById('error');
          const checks=[], results=[];
          function refresh(){
            reference.disabled=!checks.some(box=>box.checked);
            checks.forEach((box,i)=>{results[i].textContent=data[box.checked?Number(reference.value):i].wall_top||'—';});
            showError('');
          }
          function showError(message){error.textContent=message;}
          function enableGenerate(){generate.disabled=false;}
          data.forEach((slab,i)=>{
            const label=slab.name+' · '+slab.slab;
            reference.add(new Option(label,i));
            const row=rows.insertRow();
            row.insertCell().textContent=label;
            const box=document.createElement('input');
            box.type='checkbox';box.checked=true;
            box.setAttribute('aria-label','Use common wall top for '+slab.name);
            box.onchange=refresh;
            row.insertCell().append(box);checks.push(box);
            results.push(row.insertCell());
          });
          reference.value=#{default};reference.onchange=refresh;refresh();
          document.getElementById('cancel').onclick=()=>sketchup.cancelSlabs();
          generate.onclick=()=>{
            generate.disabled=true;showError('');
            sketchup.generateSlabs(JSON.stringify({reference:Number(reference.value),common:checks.map(box=>box.checked)}));
          };
        </script></html>
      HTML
      dialog.show
    end

    def generate_configured(_type,_level,_pending,update_walls:true,update_brick_finish:false,show_result:true,wall_reference_mm:nil,wall_references_mm:nil)
      model=Sketchup.active_model;level=_level;pending=_pending
      specs=split_shared_boundaries(pending.each_with_index.map do |(_,spec),index|
        wall_references_mm ? spec.merge('wall_reference_mm'=>wall_references_mm.fetch(index)) : spec
      end)
      neighbours=generated_neighbours(model,level)
      raise ArgumentError,'Draw at least one reviewed slab footprint first.' if specs.empty?
      validate_non_overlapping!(specs)
      walls=level_walls(model,level)
      raise ArgumentError,"No SBG walls were found for #{level['name']}." if update_walls && walls.empty?
      updates=update_walls ? wall_updates(walls,specs,level,wall_reference_mm:wall_reference_mm) : []
      committed=SolidBuildingGroupBuild.with_operation('SBG generate reviewed slab stage') do |m|
        slabs=specs.map do |spec|
          if spec['construction_kind']=='timber'
            floor=TimberFloor::DEFAULT.merge(spec['construction_spec'] || {}).merge('type'=>spec['type'])
            thickness=floor['joist_depth'].to_f+floor['sheet'].to_f+(spec['type']==TimberFloor::TYPES.first ? 0.0 : floor['bearer_depth'].to_f)
            floor['floor_alignment'] ||= 'frame'
            support_outline=FloorConstruction.aligned_outline(floor,spec['outline_mm'],walls)
            built=TimberFloor.build(m,nil,floor.merge('outline_mm'=>support_outline,'bearing_level'=>spec['top_mm'].to_f-thickness,'unit_id'=>spec['unit_id'],'level_id'=>spec['level_id']))
            built.set_attribute(D,'level_id',spec['level_id']);built.set_attribute(D,'level_name',spec['level_name'])
            built.set_attribute(D,'unit_id',spec['unit_id']) if spec['unit_id']
            built
          else
            edge_rebates=if update_walls
              edge_rebates_for(spec,specs+neighbours,walls)
            else
              spec['outline_mm'].each_index.to_h { |i| [i.to_s,{'width_mm'=>0.0,'drop_mm'=>0.0}] }
            end
            edge_rebates=spec.fetch('construction_spec',{}).fetch('edge_rebates',edge_rebates)
            SlabTool.build(m,nil,SlabTool::REFERENCE.merge(spec['construction_spec'] || {}).merge('type'=>spec['type'],'outline_mm'=>spec['outline_mm'],
              'top_mm'=>spec['top_mm'],'level_id'=>spec['level_id'],'unit_id'=>spec['unit_id'],'level_name'=>spec['level_name'],
              'edge_rebates'=>edge_rebates,'edge_band_widths'=>edge_bands_for(spec,specs+neighbours)))
          end
        end
        if update_brick_finish && !update_walls
          apply_brick_finish_updates(m,brick_finish_updates(walls,slabs))
        else
          apply_wall_updates(m,updates,level)
        end
        pending.each{|group,_spec|group.erase! if group.valid?}
        m.selection.clear;slabs.each{|slab|m.selection.add(slab)}
        :slabs_generated
      end
      return unless committed==:slabs_generated

      message="Generated #{specs.length} SBG floor section(s)."
      message+=' Applied their reviewed levels to the adjoining walls.' if update_walls
      UI.messagebox(message) if show_result
      true
    end

    # Existing assemblies describe junctions only; never rebuild or consume them.
    def generated_neighbours(model,level)
      display_records(model,level['id']).filter_map do |group,display|
        next unless display['status']=='generated'
        key=group.get_attribute(D,'kind')=='floor' ? 'timber_floor_spec' : 'slab_spec_json'
        saved=JSON.parse(group.get_attribute(D,key,'{}')) rescue nil
        next unless saved && (!defined?(BuildingContext) || BuildingContext.matches?(model,group,saved))
        next if saved['type']=='Slab on ground'
        display.merge('type'=>saved['type'])
      end
    end

    def validate_non_overlapping!(specs)
      specs.combination(2) do |a,b|
        overlap=FloorOutline.clip(FloorOutline.triangles(a['outline_mm']),FloorOutline.triangles(b['outline_mm'])).sum{|poly|FloorOutline.area(poly).abs}
        raise ArgumentError,"#{a['name']} overlaps #{b['name']}. Make the slab footprints meet at an edge without overlapping." if overlap>1.0
      end
    end

    # Insert every neighbouring footprint endpoint into the matching edge.
    # Each resulting edge is therefore wholly external or wholly shared, so a
    # short internal return cannot inherit an outside footing by accident.
    def split_shared_boundaries(specs)
      specs.map do |spec|
        polygon=spec['outline_mm']
        expanded=polygon.each_index.flat_map do |i|
          a=polygon[i];b=polygon[(i+1)%polygon.length]
          dx=b[0]-a[0];dy=b[1]-a[1];den=dx*dx+dy*dy
          cuts=[0.0]
          specs.each do |other|
            next if other.equal?(spec)
            other['outline_mm'].each do |point|
              next if den.zero?
              t=((point[0]-a[0])*dx+(point[1]-a[1])*dy)/den.to_f
              cuts<<t if t>0.0001 && t<0.9999 && point_segment_distance(point,a,b)<1.0
            end
          end
          cuts.uniq.sort.map{|t|[a[0]+dx*t,a[1]+dy*t]}
        end
        spec.merge('outline_mm'=>FloorOutline.validate(expanded))
      end
    end

    def level_walls(model,level)
      expected="SBG_MODEL_#{level['id'].to_s.upcase.tr('-','_')}"
      model.entities.grep(Sketchup::Group).select do |wall|
        next false if defined?(BuildingContext) && !BuildingContext.matches?(model,wall)
        wall.valid? && wall.get_attribute(D,'kind')=='wall' &&
          (wall.layer.name==expected || (wall.bounds.min.z.to_mm-level['rl_mm']).abs<50)
      end
    end

    def timber_support_outline(spec,walls)
      reviewed=FloorOutline.validate(spec['outline_mm'])
      reviewed_parts=FloorOutline.triangles(reviewed)
      supported=walls.flat_map do |wall|
        path=SegmentWalls.path(wall,:frame_outer)
        next [] unless path.size>=4 && path.first.distance(path.last).to_mm<0.01
        frame=FloorOutline.validate(path[0...-1].map{|point|[point.x.to_mm,point.y.to_mm]})
        FloorOutline.clip(reviewed_parts,FloorOutline.triangles(frame))
      end
      loops=FloorOutline.union_loops(supported).select{|polygon|FloorOutline.area(polygon)>1.0}
      raise ArgumentError,"#{spec['name']} does not form one supported floor area inside the 90 mm wall frame." unless loops.length==1
      polygon=loops.first
      loop do
        index=polygon.each_index.find do |i|
          a=polygon[i-1];b=polygon[i];c=polygon[(i+1)%polygon.length]
          u=[b[0]-a[0],b[1]-a[1]];v=[c[0]-b[0],c[1]-b[1]]
          denominator=Math.hypot(*u)*Math.hypot(*v)
          denominator>0 && (u[0]*v[1]-u[1]*v[0]).abs/denominator<Math.sin(Math::PI/180) && u[0]*v[0]+u[1]*v[1]>0
        end
        break unless index && polygon.length>3
        polygon.delete_at(index)
      end
      FloorOutline.validate(polygon)
    end

    def midpoint(a,b);[(a[0]+b[0])/2.0,(a[1]+b[1])/2.0];end
    def point_segment_distance(p,a,b)
      dx=b[0]-a[0];dy=b[1]-a[1];den=dx*dx+dy*dy
      return Math.hypot(p[0]-a[0],p[1]-a[1]) if den.zero?
      t=[[(p[0]-a[0])*dx+(p[1]-a[1])*dy,0].max,den].min/den
      Math.hypot(p[0]-(a[0]+t*dx),p[1]-(a[1]+t*dy))
    end
    def parallel?(a,b,c,d)
      ux=b[0]-a[0];uy=b[1]-a[1];vx=d[0]-c[0];vy=d[1]-c[1]
      den=Math.hypot(ux,uy)*Math.hypot(vx,vy)
      den>0 && (ux*vy-uy*vx).abs/den<Math.sin(3*Math::PI/180)
    end
    def shared_edge?(spec,edge_index,specs)
      p=spec['outline_mm'];a=p[edge_index];b=p[(edge_index+1)%p.length];m=midpoint(a,b)
      specs.any? do |other|
        next false if other.equal?(spec)
        next false if other['type']=='Slab on ground'
        q=other['outline_mm']
        q.each_index.any?{|i|c=q[i];d=q[(i+1)%q.length];parallel?(a,b,c,d)&&point_segment_distance(m,c,d)<5}
      end
    end
    def nearest_wall_segment(point,walls,role=:outer)
      walls.filter_map do |wall|
        path=SegmentWalls.path(wall,role)
        path.each_cons(2).with_index.map{|(a,b),i|[point_segment_distance(point,[a.x.to_mm,a.y.to_mm],[b.x.to_mm,b.y.to_mm]),wall,i]}
      end.flatten(1).min_by(&:first)
    end

    def edge_rebates_for(spec,specs,walls)
      if spec['type']=='Slab on ground'
        return spec['outline_mm'].each_index.to_h { |i| [i.to_s,{'width_mm'=>0.0,'drop_mm'=>0.0}] }
      end
      spec['outline_mm'].each_index.to_h do |i|
        if shared_edge?(spec,i,specs)
          [i.to_s,{'width_mm'=>0.0,'drop_mm'=>0.0}]
        else
          p=spec['outline_mm'];match=nearest_wall_segment(midpoint(p[i],p[(i+1)%p.length]),walls)
          raise ArgumentError,"#{spec['name']} edge #{i+1} is not aligned with an SBG wall." unless match && match[0]<250
          parameters=SegmentWalls.parameters(match[1],match[2])
          brick=!!parameters['brick_sill_rule']
          [i.to_s,{'width_mm'=>brick ? 160.0 : 0.0,'drop_mm'=>brick ? 172.0 : 0.0}]
        end
      end
    end

    def edge_bands_for(spec,specs)
      width=spec['type']==SlabTool::TYPES.last ? Float(spec.fetch('foundation_width_mm',230.0)) : SlabTool::REFERENCE['edge_mm'].to_f
      spec['outline_mm'].each_index.to_h{|i|[i.to_s,shared_edge?(spec,i,specs) ? 0.0 : width]}
    end

    def segment_intersection_parameter(a,b,c,d)
      rx=b[0]-a[0];ry=b[1]-a[1];sx=d[0]-c[0];sy=d[1]-c[1]
      den=rx*sy-ry*sx
      return nil if den.abs<0.001
      qx=c[0]-a[0];qy=c[1]-a[1]
      t=(qx*sy-qy*sx)/den.to_f
      u=(qx*ry-qy*rx)/den.to_f
      t if t.between?(-0.0001,1.0001) && u.between?(-0.0001,1.0001)
    end

    def segment_cuts(a,b,specs)
      aa=[a.x.to_mm,a.y.to_mm];bb=[b.x.to_mm,b.y.to_mm]
      length=Math.hypot(bb[0]-aa[0],bb[1]-aa[1])
      cuts=[0.0,1.0]
      specs.each do |spec|
        polygon=spec['outline_mm']
        polygon.each_index do |i|
          t=segment_intersection_parameter(aa,bb,polygon[i],polygon[(i+1)%polygon.length])
          cuts<<[[t,0.0].max,1.0].min if t && t>0.0001 && t<0.9999
        end
        polygon.each do |point|
          dx=bb[0]-aa[0];dy=bb[1]-aa[1];den=dx*dx+dy*dy
          next if den.zero?
          t=((point[0]-aa[0])*dx+(point[1]-aa[1])*dy)/den.to_f
          cuts<<t if t>0.0001 && t<0.9999 && point_segment_distance(point,aa,bb)<35
        end
      end
      tolerance=[1.0/length,0.00001].max
      cuts.sort.each_with_object([]){|value,out|out<<value if out.empty? || value-out.last>tolerance}
    end

    def slab_at(point,specs,preferred_point=nil)
      candidates=specs.select do |spec|
        FloorOutline.contains?(spec['outline_mm'],point) ||
          spec['outline_mm'].each_index.any?{|i|point_segment_distance(point,spec['outline_mm'][i],spec['outline_mm'][(i+1)%spec['outline_mm'].length])<5}
      end
      levels=candidates.map{|spec|spec['top_mm'].to_f.round(3)}.uniq
      if levels.length>1 && preferred_point
        preferred=candidates.select{|spec|FloorOutline.contains?(spec['outline_mm'],preferred_point)}
        preferred_levels=preferred.map{|spec|spec['top_mm'].to_f.round(3)}.uniq
        candidates=preferred if preferred_levels.length==1
        levels=preferred_levels if preferred_levels.length==1
      end
      raise ArgumentError,'A wall section lies on two different slab levels. Adjust the reviewed slab boundary so each frame section has one bearing level.' if levels.length>1
      candidates.first
    end

    def supporting_floor_depth_mm(spec)
      construction=spec['construction_spec'] || {}
      if spec['construction_kind']=='timber'
        floor=TimberFloor::DEFAULT.merge(construction).merge('type'=>spec['type'])
        floor['joist_depth'].to_f+floor['sheet'].to_f+
          (spec['type']==TimberFloor::TYPES.first ? 0.0 : floor['bearer_depth'].to_f)
      else
        construction.fetch('depth_mm',0.0).to_f
      end
    end

    def wall_updates(walls,specs,level,wall_reference_mm:nil)
      specs=specs.reject { |spec| spec['type']=='Slab on ground' }
      walls.filter_map do |wall|
        centre=Generators.wall_points(wall)
        frame=SegmentWalls.path(wall,:frame_outer)
        outer=SegmentWalls.path(wall,:outer)
        next if centre.length<2 || frame.length!=centre.length
        new_points=[centre.first]
        new_records={}
        interval_map={}
        next_index=0
        touched=false
        wall_openings=Generators.wall_openings(wall)
        frame.each_cons(2).with_index do |(a,b),index|
          cuts=segment_cuts(a,b,specs)
          outside_start,outside_end=outer[index,2]
          centre_start,centre_end=centre[index,2]
          length=outside_start.distance(outside_end).to_mm
          direction=outside_start.vector_to(outside_end).normalize
          centre_direction=centre_start.vector_to(centre_end).normalize
          split_points={}
          offsets=cuts.to_h do |cut|
            offset=if cut==0.0
              0.0
            elsif cut==1.0
              length
            else
              point=Geom.linear_combination(1.0-cut,a,cut,b)
              station=centre_start.vector_to(point).dot(centre_direction)
              split_points[cut]=centre_start.offset(centre_direction,station)
              outside_start.vector_to(point).dot(direction).to_mm
            end
            [cut,offset]
          end
          # A frame-side intersection at the exterior mitre is already a wall endpoint.
          cuts.reject! do |cut|
            next false if cut==0.0 || cut==1.0
            offset=offsets.fetch(cut)
            offset<=0.01 || offset>=length-0.01
          end
          openings=wall_openings.select{|opening|opening['segment_index'].to_i==index}
          intervals=[]
          cuts.each_cons(2) do |from,to|
            sample=Geom.linear_combination(1.0-(from+to)/2.0,a,(from+to)/2.0,b)
            centre_sample=Geom.linear_combination(1.0-(from+to)/2.0,centre[index],(from+to)/2.0,centre[index+1])
            slab=slab_at([sample.x.to_mm,sample.y.to_mm],specs,[centre_sample.x.to_mm,centre_sample.y.to_mm])
            parameters=SegmentWalls.parameters(wall,index).dup
            if slab
              original=parameters.fetch('pre_slab_wall_height_mm',parameters['wall_height_mm']).to_f
              offset=slab['top_mm'].to_f-level['rl_mm'].to_f
              reference=slab.fetch('wall_reference_mm',wall_reference_mm)
              reference_offset=if reference
                reference.to_f-level['rl_mm'].to_f
              else
                parameters.fetch('wall_top_reference_offset_mm',0).to_f
              end
              parameters['pre_slab_wall_height_mm']=original
              parameters['wall_top_reference_offset_mm']=reference_offset
              parameters['floor_base_offset_mm']=offset
              parameters['wall_height_mm']=original+reference_offset-offset
              if slab['construction_kind'].to_s=='timber'
                # Every external facade continues to the underside of a
                # framed floor. The finish type must not leave masonry or
                # another facade stopping at finished-floor level.
                parameters['external_finish_down_mm']=supporting_floor_depth_mm(slab)
              elsif parameters['construction_type']=='cladding'
                parameters['external_finish_down_mm']=supporting_floor_depth_mm(slab)
              elsif parameters['brick_sill_rule']
                parameters['external_finish_down_mm']=172.0
              end
              touched=true
            end
            previous=intervals.last
            cut_mm=offsets.fetch(from)
            crosses_opening=openings.any? do |opening|
              offset=opening['offset_mm'].to_f
              cut_mm>offset && cut_mm<offset+opening['width_mm'].to_f
            end
            # Keep an opening intact when the outline cut changes no wall settings.
            if crosses_opening && previous && previous[2]==parameters
              previous[1]=to
            else
              intervals<<[from,to,parameters]
            end
          end
          intervals.each_with_index do |(from,to,parameters),piece|
            new_records[next_index.to_s]=parameters
            interval_map[[index,piece]]={index:next_index,from_mm:offsets.fetch(from),to_mm:offsets.fetch(to)}
            new_points<<(to==1.0 ? centre_end : split_points.fetch(to))
            next_index+=1
          end
        end
        next unless touched
        openings=wall_openings.map do |opening|
          old_index=opening['segment_index'].to_i
          start_mm=opening['offset_mm'].to_f
          finish_mm=start_mm+opening['width_mm'].to_f
          tolerance=outer[old_index].distance(outer[old_index+1]).to_mm*0.0001
          match=interval_map.find{|(key,item)|key[0]==old_index && start_mm>=item[:from_mm]-tolerance && finish_mm<=item[:to_mm]+tolerance}
          raise ArgumentError,"A slab-level transition crosses #{opening['label'] || opening['id']}. Adjust the slab junction before generating." unless match
          item=match[1]
          height=new_records.fetch(item[:index].to_s)['wall_height_mm'].to_f
          if opening['sill_mm'].to_f+opening['height_mm'].to_f>height+0.01
            raise ArgumentError,"#{opening['label'] || opening['id']} is taller than the wall above its slab. Review the wall-height reference."
          end
          opening.merge('segment_index'=>item[:index],'offset_mm'=>start_mm-item[:from_mm])
        end
        {wall:wall,points:new_points,records:new_records,openings:openings}
      end
    end

    def brick_finish_updates(walls,slabs)
      specs=slabs.filter_map do |slab|
        raw=slab.get_attribute(D,'slab_spec_json')
        JSON.parse(raw) if raw
      end
      walls.filter_map do |wall|
        outer=SegmentWalls.path(wall,:outer);records=SegmentWalls.records(wall).dup;changed=false
        outer.each_cons(2).with_index do |(a,b),index|
          parameters=SegmentWalls.parameters(wall,index)
          next unless parameters['brick_sill_rule']
          aa=[a.x.to_mm,a.y.to_mm];bb=[b.x.to_mm,b.y.to_mm]
          drops=specs.flat_map do |spec|
            next [] unless (a.z.to_mm+parameters.fetch('floor_base_offset_mm',0).to_f-spec['top_mm'].to_f).abs<1
            polygon=spec['outline_mm']
            polygon.each_index.filter_map do |i|
              rebate=(spec['edge_rebates'] || {})[i.to_s] || {}
              next unless rebate['width_mm'].to_f>0 && rebate['drop_mm'].to_f>0
              c=polygon[i];d=polygon[(i+1)%polygon.length]
              next unless parallel?(aa,bb,c,d)
              length=Math.hypot(bb[0]-aa[0],bb[1]-aa[1])
              positions=[c,d].map{|point|((point[0]-aa[0])*(bb[0]-aa[0])+(point[1]-aa[1])*(bb[1]-aa[1]))/length}.sort
              next unless [length,positions.last].min-[0,positions.first].max>5
              next unless [point_segment_distance(aa,c,d),point_segment_distance(bb,c,d),point_segment_distance(c,aa,bb),point_segment_distance(d,aa,bb)].min<5
              unless point_segment_distance(aa,c,d)<5 && point_segment_distance(bb,c,d)<5
                raise ArgumentError,'A brick rebate covers only part of a wall segment. Keep its existing finish and use reviewed floor generation for that junction.'
              end
              rebate['drop_mm'].to_f
            end
          end.uniq
          raise ArgumentError,'A wall segment meets conflicting brick rebate depths; no finish was changed.' if drops.length>1
          next if drops.empty? || (parameters.fetch('external_finish_down_mm',0).to_f-drops.first).abs<0.001
          records[index.to_s]=parameters.merge('external_finish_down_mm'=>drops.first);changed=true
        end
        {wall:wall,points:Generators.wall_points(wall),records:records,openings:Generators.wall_openings(wall)} if changed
      end
    end

    def apply_brick_finish_updates(model,updates)
      updates.each do |update|
        wall=update[:wall]
        raise ArgumentError,'Roof-fitted wall finishes require their existing detail workflow.' if wall.get_attribute(D,'roof_infill_json') || wall.get_attribute(D,'footing_infill_json')
        layers=wall.entities.grep(Sketchup::Group).select{|group|group.layer.name=='SB_WALL_EXTERNAL_FINISH'}
        raise ArgumentError,'No existing brick finish was found; no wall was changed.' if layers.empty?
        wall.set_attribute(D,'segment_parameters_json',update[:records].to_json)
        layers.each do |previous|
          index=previous.get_attribute(D,'wall_segment_index')
          indices=index.nil? ? (0...update[:points].length-1).to_a : [index]
          replacement=Generators.wall_layer_group(model,wall,previous.name,'SB_WALL_EXTERNAL_FINISH')
          scratch=wall.entities.add_group
          begin
            indices.each do |i|
              parameters=SegmentWalls.parameters(wall,i).merge('_segment_index'=>i)
              raise ArgumentError,'A roof-fitted brick head must keep its existing detail workflow.' if parameters['external_head_infill'] || Catalogue.walls.fetch(parameters['profile_name'])[:masonry_leaves_mm]
              before=replacement.entities.to_a
              Generators.build_solid_finish_layers(model,wall,Generators.wall_points_local(wall),
                parameters['wall_height_mm'].to_f.mm,update[:openings],parameters,replacement,scratch)
              offset=parameters.fetch('floor_base_offset_mm',0).to_f
              children=replacement.entities.to_a-before
              replacement.entities.transform_entities(Geom::Transformation.translation([0,0,offset.mm]),children) if offset.abs>0.001 && !children.empty?
            end
            replacement.set_attribute(D,'wall_segment_index',index) unless index.nil?
            replacement.hidden=previous.hidden?
            previous.erase!
          ensure
            scratch.erase! if scratch.valid?
          end
        end
      end
    end

    def opening_states(model,wall,openings)
      objects=model.entities.grep(Sketchup::Group).select{|group|%w[door window].include?(group.get_attribute(D,'kind')) && Generators.host_wall_for(model,group)==wall}
      raise ArgumentError,"Opening schedule and assemblies disagree for #{wall.name}." unless objects.length==openings.length
      objects.to_h do |object|
        kind=object.get_attribute(D,'kind');spec=JSON.parse(object.get_attribute(D,"#{kind}_spec_json",'{}'))
        [spec['id'],{object:object,name:object.name,door_open:object.get_attribute(D,'interaction_open',false),window_open:object.get_attribute(D,'is_open',false),open_sashes:object.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'is_open',false)}.map{|g|[g.get_attribute(D,'sash_index'),g.get_attribute(D,'band')]} }]
      end
    end

    def apply_wall_updates(model,updates,_level)
      updates.each do |update|
        wall=update[:wall]
        states=opening_states(model,wall,update[:openings])
        local=update[:points].map{|point|point.transform(wall.transformation.inverse)}
        wall.set_attribute(D,'centreline_mm',local.map{|point|point.to_a.map(&:to_mm)}.to_json)
        wall.set_attribute(D,'segment_parameters_json',update[:records].to_json)
        wall.set_attribute(D,'openings_json',update[:openings].to_json)
        Generators.rebuild_wall(model,wall)
        update[:openings].each do |spec|
          state=states.fetch(spec['id'])
          generator=spec['kind']=='window' ? :insert_window : :insert_door
          replacement=Generators.public_send(generator,model,wall,spec['width_mm'],spec['height_mm'],spec['sill_mm'],segment_index:spec['segment_index'].to_i,offset_mm:spec['offset_mm'],options:spec.merge('skip_wall_rebuild'=>true))
          replacement.name=state[:name];replacement.layer=wall.layer
          model.entities.erase_entities(state[:object]) if state[:object].valid?
          if spec['kind']=='door' && state[:door_open]
            InteractionUpgrade.toggle(model,replacement)
          elsif spec['kind']=='window'
            if state[:window_open]
              WindowSashes.toggle(replacement)
            else
              replacement.entities.grep(Sketchup::Group).each do |sash|
                next unless sash.get_attribute(D,'operation')=='awning' && state[:open_sashes].include?([sash.get_attribute(D,'sash_index'),sash.get_attribute(D,'band')])
                WindowSashes.toggle(replacement,sash)
              end
            end
          end
        end
      end
    end
  end

  if defined?(Sketchup::Overlay)
    class SlabFootprintOverlay < Sketchup::Overlay
      ID='solidbuildinggroup.slab_footprints'
      def initialize;super(ID,'SBG Slab Footprints',description:'Reviewed slab footprints awaiting generation.');end
      def draw(view)
        model=view.model
        return unless defined?(TraceViewModes) && TraceViewModes.trace_scene? && TraceViewModes.mode(model)=='slabs'
        level=SlabStage.active_level(model,require_unit:false) rescue nil
        return unless level
        SlabStage.display_records(model,level['id']).each do |group,spec|
          next if group.hidden? && spec['status']!='generated'
          z=spec['top_mm'].to_f+2
          triangles=FloorOutline.triangles(spec['outline_mm'])
          view.drawing_color=Sketchup::Color.new(0,190,220,70)
          triangles.each do |triangle|
            screen=triangle.map{|x,y|s=view.screen_coords(Geom::Point3d.new(x.mm,y.mm,z.mm));Geom::Point3d.new(s.x,s.y,0)}
            view.draw2d(GL_TRIANGLES,screen)
          end
          points=spec['outline_mm'].map{|x,y|s=view.screen_coords(Geom::Point3d.new(x.mm,y.mm,z.mm));Geom::Point3d.new(s.x,s.y,0)}
          view.drawing_color='white';view.line_width=6;view.draw2d(GL_LINE_LOOP,points)
          view.drawing_color=Sketchup::Color.new(0,190,220);view.line_width=3;view.draw2d(GL_LINE_LOOP,points)
          centre=Geom::Point3d.new(points.sum(&:x)/points.length,points.sum(&:y)/points.length,0)
          view.draw_text(centre,"#{spec['name']}  #{spec['relative_top_mm'].to_f >= 0 ? '+' : ''}#{MeasurementUnits.format_length_mm(spec['relative_top_mm'])}")
        end
      end
      def getExtents;Sketchup.active_model.bounds;end
    end
    module SlabFootprintOverlayInstaller
      extend self
      def install(model=Sketchup.active_model)
        return unless model.respond_to?(:overlays)
        existing=model.overlays.find{|overlay|overlay.overlay_id==SlabFootprintOverlay::ID}
        unless existing
          existing=SlabFootprintOverlay.new;model.overlays.add(existing)
        end
        existing.enabled=true
      end
    end
  end
end

SolidBuildingGroupBuild::SlabFootprintOverlayInstaller.install if defined?(SolidBuildingGroupBuild::SlabFootprintOverlayInstaller)
