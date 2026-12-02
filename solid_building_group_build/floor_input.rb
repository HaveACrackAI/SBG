# frozen_string_literal: true
require_relative 'measurement_units'
require_relative 'floor_outline'
require_relative 'slab_stage'
require_relative 'floor_library'
require_relative 'construction_defaults'
module SolidBuildingGroupBuild
  module FloorInput
    extend self
    ASSEMBLY_OPTIONS=['Waffle pod slab','Stiffened raft slab','Slab on ground','Infill slab','Cassette floor system','Bearers and joists','Balcony','Ceiling'].freeze

    def choose_assembly(default=nil,allow_ceiling:true)
      saved=ConstructionDefaults.specification('floor')
      if default.nil?
        type=saved&.dig('construction','type')
        default=type==TimberFloor::TYPES.first ? 'Cassette floor system' : type==TimberFloor::TYPES[1] ? 'Bearers and joists' : (type || 'Waffle pod slab')
      end
      options=allow_ceiling ? ASSEMBLY_OPTIONS : ASSEMBLY_OPTIONS.reject{|item|item=='Ceiling'}
      selected=options.include?(default) ? default : options.first
      input=UI.inputbox(['Floor / ceiling assembly'],[selected],[options.join('|')],'SBG Floor and ceiling')
      return unless input
      case input.first
      when 'Balcony' then [:balcony,TimberFloor::TYPES.last]
      when 'Ceiling' then [:ceiling,nil]
      when 'Cassette floor system' then [:timber,TimberFloor::TYPES.first]
      when 'Bearers and joists' then [:timber,TimberFloor::TYPES[1]]
      else [:slab,input.first]
      end
    end

    def construction_spec(kind,type,step_defaults:nil,&callback)
      if callback && %i[timber slab].include?(kind)
        spec=if kind==:timber
          TimberFloor::DEFAULT.merge('type'=>type,'joist_depth'=>300.0,'rim_depth'=>300.0)
        else
          SlabTool::REFERENCE.merge('type'=>type,'pod_mm'=>type==SlabTool::TYPES.first ? 1090.0 : 3000.0,'rib_mm'=>type==SlabTool::TYPES.first ? 110.0 : 400.0)
        end
        spec.merge!('topping_mm'=>100.0,'depth_mm'=>100.0,'rebate_width_mm'=>0.0,'rebate_drop_mm'=>0.0) if type=='Slab on ground'
        spec.merge!('footing_thickness_mm'=>200.0,'foundation_width_mm'=>230.0) if type=='Infill slab'
        saved=ConstructionDefaults.specification('floor')
        if kind==:timber && LibraryAdapter.us_residential? && saved&.dig('assembly_kind')!='timber'
          saved=ConstructionDefaults.specification('timber_floor')
        end
        if saved && saved['assembly_kind']==kind.to_s && saved.dig('construction','type')==type
          spec.merge!(saved['construction'])
        end
        spec['edge_rebates']=step_defaults if kind==:slab && step_defaults
        return FloorLibrary.show(kind:kind,spec:spec) { |configured| callback.call([configured,FloorConstruction.thickness(kind,configured)]) }
      end
      if kind==:slab
        if type=='Slab on ground'
          values=MeasurementUnits.inputbox(['Slab thickness (mm)'],[100.0],'SBG slab on ground', lengths: [0])
          return unless values
          thickness=Float(values.first)
          raise ArgumentError,'Slab thickness must be positive and finite.' unless thickness.finite? && thickness>0
          return [{'type'=>type,'topping_mm'=>thickness,'depth_mm'=>thickness,'rebate_width_mm'=>0.0,'rebate_drop_mm'=>0.0},thickness]
        end
        v=MeasurementUnits.inputbox(['Topping (mm)','Pod height / depth below topping (mm)','Perimeter beam width (mm)','Pod width / clear rib spacing (mm)','Rib width (mm)','Whole-edge rebate width (mm)','Whole-edge rebate drop (mm)'],[100,300,400,type==SlabTool::TYPES.first ? 1090 : 3000,type==SlabTool::TYPES.first ? 110 : 400,160,172],'SBG slab construction', lengths: [0,1,2,3,4,5,6])
        return unless v
        t,h,e,pod,rib,rw,drop=v.map{|n|Float(n)}
        spec={'type'=>type,'topping_mm'=>t,'depth_mm'=>t+h,'edge_mm'=>e,'pod_mm'=>pod,'rib_mm'=>rib,'rebate_width_mm'=>rw,'rebate_drop_mm'=>drop}
        if type==SlabTool::TYPES.last
          v=MeasurementUnits.inputbox(['Strip footing thickness (mm)','Foundation masonry width (mm)'],[200,230],'SBG infill foundations', lengths: [0,1]);return unless v
          spec.merge!('footing_thickness_mm'=>Float(v[0]),'foundation_width_mm'=>Float(v[1]))
        end
        [spec,t+h]
      elsif kind==:timber
        v=MeasurementUnits.inputbox(['Joist direction','Joist depth (mm)','Joist width (mm)','Joist centres (mm)','Sheet thickness (mm)','Bearer depth (mm)','Bearer width (mm)','Bearer centres (mm)'],['Y',300,45,450,19,140,90,1800],['X|Y','','','','','','',''],'SBG timber floor construction', lengths: [1,2,3,4,5,6,7]);return unless v
        spec=TimberFloor::DEFAULT.merge(%w[direction joist_depth joist_width spacing sheet bearer_depth bearer_width bearer_spacing].zip(v).to_h).merge('type'=>type)
        spec['rim_depth']=Float(spec['joist_depth'])
        thickness=Float(spec['joist_depth'])+Float(spec['sheet'])+(type==TimberFloor::TYPES.first ? 0 : Float(spec['bearer_depth']))
        [spec,thickness]
      else
        v=MeasurementUnits.inputbox(['Ceiling lining','Thickness (mm)'],['Gyprock 10mm Standard',10],'SBG ceiling', lengths: [1]);return unless v
        spec={'lining'=>v[0],'thickness_mm'=>Float(v[1])}
        [spec,spec['thickness_mm']]
      end
    end
    def start(kind,type=nil)
      return SlabStage.start(type) if kind==:slab && type && defined?(TraceViewModes) && TraceViewModes.trace_scene?(Sketchup.active_model.pages.selected_page)
      m=Sketchup.active_model
      raise ArgumentError,'Exit group editing before creating a floor.' if m.active_path
      SlabStage.active_level(m) if kind==:balcony
      face=m.selection.grep(Sketchup::Face).first
      wall=m.selection.grep(Sketchup::Group).find{|g|g.get_attribute(SlabTool::D,'kind')=='wall'}
      options=['Draw closed outline','Selected face','Selected wall boundary']
      options=options.first(2) if kind==:balcony
      options<<'Existing wall / balcony workflow' if kind==:timber
      choice=UI.inputbox(['Footprint source'],[face ? options[1] : wall ? options[2] : options[0]],[options.join('|')],'SBG floor outline')
      return unless choice
      case choice.first
      when 'Existing wall / balcony workflow' then TimberFloor.start
      when options[0] then m.select_tool(Draw.new(kind,type))
      when options[1]
        raise ArgumentError,'Select a single horizontal face first.' unless face && m.selection.grep(Sketchup::Face).size==1
        p,z=FloorOutline.from_face(face);configure(kind,type,p,z)
      when options[2]
        raise ArgumentError,'Select a closed SBG wall run first.' unless wall && Generators.wall_container_axes_valid?(wall)
        existing_kind=kind==:timber ? 'floor' : kind.to_s
        duplicate=m.entities.grep(Sketchup::Group).any? do |g|
          next false unless g.get_attribute(SlabTool::D,'kind')==existing_kind
          host=g.get_attribute(SlabTool::D,'host_wall_pid')
          host ||= JSON.parse(g.get_attribute(SlabTool::D,'ceiling_spec_json','{}'))['host_wall_pid'] if kind==:ceiling
          host==wall.persistent_id
        end
        raise ArgumentError,'This wall already has that assembly. Use Edit instead.' if duplicate
        side=kind==:slab ? :outer : kind==:ceiling ? :inner : :frame_outer
        path=SegmentWalls.path(wall,side)
        raise ArgumentError,'Wall boundary must be closed and level.' unless path.size>=4 && path.first.distance(path.last).to_mm<0.01 && path.all?{|v|(v.z-path.first.z).to_mm.abs<0.01}
        p=FloorOutline.validate(path[0...-1].map{|v|[v.x.to_mm,v.y.to_mm]});z=path.first.z.to_mm
        if kind!=:slab
          heights=(0...path.size-1).map{|i|s=SegmentWalls.parameters(wall,i);raise ArgumentError,'Use face or point placement for sloping wall tops.' unless s['top_profile']=='standard';s['wall_height_mm'].to_f}
          raise ArgumentError,'Wall top levels differ.' unless heights.max-heights.min<0.01
          z+=heights.first
        end
        configure(kind,type,p,z,wall)
      end
    rescue ArgumentError=>e
      UI.messagebox(e.message)
    end
    def configure(kind,type,p,z,wall=nil)
      return configure_balcony(p,z) if kind==:balcony
      m=Sketchup.active_model
      if kind==:timber && !type
        types=TimberFloor::TYPES.first(2);labels=types.map{|item|TimberFloor.display_type(item)}
        chosen=UI.inputbox(['Floor construction'],[labels.first],[labels.join('|')],'SBG timber floor')
        return unless chosen
        type=TimberFloor.canonical_type(chosen.first)
      end
      if %i[timber slab].include?(kind)
        steps=if kind==:slab && wall
          SlabStage.edge_rebates_for({'outline_mm'=>p,'type'=>type,'name'=>'Slab'},[],[wall])
        end
        return construction_spec(kind,type,step_defaults:steps) { |configured| configure_construction(kind,type,p,z,wall,configured) }
      end
      configured=construction_spec(kind,type);return unless configured
      configure_construction(kind,type,p,z,wall,configured)
    rescue ArgumentError=>e
      UI.messagebox(e.message)
    end
    def configure_construction(kind,type,p,z,wall,configured)
      m=Sketchup.active_model
      s,thickness=configured
      context=BuildingContext.current(m) if defined?(BuildingContext)
      s.merge!(context) if context
      trace_floor=kind==:timber && defined?(TraceViewModes) && TraceViewModes.trace_scene?(m.pages.selected_page)
      if trace_floor
        level=SlabStage.active_level(m)
        v=MeasurementUnits.inputbox(['Floor surface offset from storey level (mm)'],[0],"SBG floor placement — #{level['name']} #{MeasurementUnits.format_length_mm(level['rl_mm'])}", lengths: [0]);return unless v
        top=level['rl_mm']+Float(v[0])
        side=s.fetch('placement_side','Below')
        s.merge!('placement_side'=>side,'placement_reference_mm'=>side=='Above' ? top-thickness : top)
        s.merge!('level_id'=>level['id'],'level_name'=>level['name'],'unit_id'=>level['unit_id'])
        walls=SlabStage.level_walls(m,level)
        raise ArgumentError,"No SBG walls were found for #{level['name']}." if walls.empty?
        s['floor_alignment'] ||= 'frame'
        p=FloorConstruction.aligned_outline(s,p,walls)
      else
        v=MeasurementUnits.inputbox(['Position relative to face/points','Vertical offset (mm)'],[kind==:timber ? s.fetch('placement_side',wall ? 'Above' : 'Below') : 'Below',0],['Below|Above',''],'SBG floor placement', lengths: [1]);return unless v
        reference=z+Float(v[1]);top=v[0]=='Below' ? reference : reference+thickness
        s.merge!('placement_side'=>v[0],'placement_reference_mm'=>reference) if kind==:timber
      end
      if kind==:timber && !trace_floor
        s['floor_alignment'] ||= 'auto'
        s['floor_source_outline_mm'] ||= p
        linked=s['floor_alignment']=='drawn' ? [] : FloorConstruction.frame_walls(m,s,wall ? [wall] : [])
        p=FloorConstruction.aligned_outline(s,p,linked)
      end
      raise ArgumentError,'Invalid floor placement.' unless top.finite? && thickness.finite? && thickness>0
      s.merge!(kind==:ceiling ? {'points_mm'=>p,'top_mm'=>top} : {'outline_mm'=>p})
      s['host_wall_pid']=wall.persistent_id if kind==:ceiling && wall
      s[kind==:slab ? 'top_mm' : 'bearing_level']=kind==:slab ? top : top-thickness unless kind==:ceiling
      return unless UI.messagebox("Create #{p.size}-edge outline, #{MeasurementUnits.format_area_m2((FloorOutline.area(p)/1_000_000))}?\nTop: #{MeasurementUnits.format_length_mm(top)}; underside: #{MeasurementUnits.format_length_mm((top-thickness))}.\nStructural sizing remains subject to engineering.",MB_YESNO)==IDYES
      UI.start_timer(0.1,false) do
        next unless Sketchup.active_model==m && !m.active_path
        SolidBuildingGroupBuild.with_operation('SBG create shaped floor') do |model|
          g=case kind;when :slab then SlabTool.build(model,wall,s);when :timber then TimberFloor.build(model,wall,s);else CeilingTool.build(model,s);end
          if trace_floor
            g.set_attribute(SlabTool::D,'level_id',level['id'])
            g.set_attribute(SlabTool::D,'level_name',level['name'])
            TimberFloor.sync_external_finish_drop(model,g,top,level['id'])
          end
          model.selection.clear;model.selection.add(g)
        end
      end
    rescue ArgumentError=>e
      UI.messagebox(e.message)
    end
    def configure_balcony(outline,_z)
      model=Sketchup.active_model
      level=SlabStage.active_level(model)
      reference=Float(level.fetch('rl_mm'))
      values=MeasurementUnits.inputbox(
        ['Finished balcony step-down (mm)','Joist direction','Joist depth (mm)','Joist width (mm)','Joist centres (mm)','Tile finish allowance (mm)','Adhesive allowance (mm)'],
        [55,'Y',190,45,450,10,5],['','X|Y','','','','',''],"SBG Balcony — #{level['name']} floor #{MeasurementUnits.format_length_mm(reference)}", lengths: [0,2,3,4,5,6])
      return unless values
      sill=reference
      drop=Float(values[0])
      depth,width,spacing,tile,adhesive=values[2..6].map{|v|Float(v)}
      raise ArgumentError,'Balcony dimensions must be finite and positive; finish allowances may be zero.' unless [sill,drop,depth,width,spacing,tile,adhesive].all?(&:finite?) && [drop,depth,width,spacing].all?{|v|v>0} && tile>=0 && adhesive>=0
      spec=TimberFloor::BALCONY_DEFAULT.merge('outline_mm'=>outline,'sill_level'=>sill,'sheet_drop'=>drop+tile+adhesive,
        'direction'=>values[1],'joist_depth'=>depth,'rim_depth'=>depth,'joist_width'=>width,'spacing'=>spacing,'tile'=>tile,'adhesive'=>adhesive,
        'bearing_level'=>sill-drop-tile-adhesive-19-depth)
      spec.merge!('level_id'=>level['id'],'level_name'=>level['name']) if level
      return unless UI.messagebox("Create balcony: #{MeasurementUnits.format_area_m2((FloorOutline.area(outline)/1_000_000))}?\nFinished surface: #{MeasurementUnits.format_length_mm((sill-drop))}; step-down: #{MeasurementUnits.format_length_mm(drop)}.\n#{MeasurementUnits.format_length_mm(19)} FC sheets, treated LVL framing and entered tile/adhesive allowances.\nSupport and structural sizing require engineering review.",MB_YESNO)==IDYES
      UI.start_timer(0.1,false) do
        next unless Sketchup.active_model==model && !model.active_path
        SolidBuildingGroupBuild.with_operation('SBG create traced balcony') do |m|
          balcony=TimberFloor.build(m,nil,spec)
          balcony.entities.grep(Sketchup::Group).each do |part|
            if %w[SB_FLOOR_RIM SB_FLOOR_JOISTS SB_FLOOR_BLOCKING SB_FLOOR_BEARERS].include?(part.layer.name)
              part.layer=TagStandard.ensure_tag(m,'SB_BALCONIES')
            end
          end
          if level
            balcony.set_attribute(TimberFloor::D,'level_id',level['id'])
            balcony.set_attribute(TimberFloor::D,'level_name',level['name'])
            balcony.layer=TagStandard.ensure_tag(m,TraceSetup.model_level_tag_name(level['id']))
          end
          m.selection.clear;m.selection.add(balcony)
        end
      rescue StandardError=>error
        UI.messagebox("SBG balcony: #{error.message}")
      end
    rescue ArgumentError=>error
      UI.messagebox(error.message)
    end

    class Draw
      def initialize(kind,type,on_finish=nil,on_cancel=nil,snap_points=[]);@kind=kind;@type=type;@on_finish=on_finish;@on_cancel=on_cancel;@snap_points=snap_points;@points=[];@ip=Sketchup::InputPoint.new;@pending=false;@completed=false;end
      def activate
        label=@kind==:zone ? 'Room zone' : (@kind==:balcony ? 'Balcony outline' : 'Floor outline')
        Sketchup.status_text="#{label}: 90-degree lock. Aim, type length + Enter (bare numbers are #{MeasurementUnits.length_unit_label}). Click start to close; blank Enter closes only an aligned final edge. Esc steps back; Esc on an empty outline exits."
        Sketchup.vcb_label="Length (#{MeasurementUnits.length_unit_label})";Sketchup.vcb_value=''
      end
      def enableVCB?;true;end
      def aligned?(a,b);(a[0]-b[0]).abs<0.001 || (a[1]-b[1]).abs<0.001;end
      def constrained(raw)
        return raw if @points.empty?
        a=@points.last;dx=raw[0]-a[0];dy=raw[1]-a[1]
        dx.abs>=dy.abs ? [raw[0],a[1]] : [a[0],raw[1]]
      end
      def snapped(point,references,view)
        @snap_reference=nil;@snap_label=nil
        return point if @points.empty?
        a=@points.last
        return point if Math.hypot(point[0]-a[0],point[1]-a[1])<0.001
        horizontal=(point[1]-a[1]).abs<0.001
        screen=->(v){view.screen_coords(Geom::Point3d.new(v[0].mm,v[1].mm,@level.mm))}
        candidates=references.filter_map do |ref|
          target=horizontal ? [ref[0],a[1]] : [a[0],ref[1]]
          next if Math.hypot(target[0]-a[0],target[1]-a[1])<0.01
          distance=screen.call(target).distance(screen.call(point))
          next if distance>10
          exact=Math.hypot(target[0]-ref[0],target[1]-ref[1])<0.001
          [distance,exact ? 0 : 1,target,ref]
        end
        selected=candidates.min_by{|v|v.first(2)}
        return point unless selected
        _,exact,target,@snap_reference=selected
        @snap_label=exact==0 ? 'Endpoint' : 'Aligned with corner'
        @snap_label='Close outline' if @points.size>=3 && target==@points.first
        target
      end
      def adjacent_floor_edges
        return [] unless %i[slab timber].include?(@kind)
        return @floor_snap_edges if @floor_snap_edges
        model=Sketchup.active_model
        level=SlabStage.active_level(model,require_unit:false) rescue nil
        unless level
          setup=JSON.parse(model.get_attribute('solid_building_group_build','trace_setup_json','{}'))
          level=Array(setup['levels']).min_by{|item|(item['rl_mm'].to_f-(@level || @hover_level)).abs}
          return [] unless level && (level['rl_mm'].to_f-(@level || @hover_level)).abs<=25
        end
        @floor_snap_edges=SlabStage.display_records(model,level['id']).flat_map do |group,spec|
          next [] if defined?(BuildingContext) && !BuildingContext.matches?(model,group,spec)
          polygon=spec['outline_mm']
          polygon.each_index.map{|i|[polygon[i],polygon[(i+1)%polygon.length]]}
        end
      end
      def snapped_floor_edge(point,view)
        @snap_reference=@snap_label=nil if @points.empty?
        return point if @points.size>=3 && point==@points.first
        screen=->(p){view.screen_coords(Geom::Point3d.new(p[0].mm,p[1].mm,(@level || @hover_level).mm))}
        choices=adjacent_floor_edges.filter_map do |a,b|
          dx=b[0]-a[0];dy=b[1]-a[1];length2=dx*dx+dy*dy
          next if length2<0.0001
          if @points.empty?
            t=[0.0,[( (point[0]-a[0])*dx+(point[1]-a[1])*dy)/length2,1.0].min].max
          else
            last=@points.last;horizontal=(point[1]-last[1]).abs<0.001
            denominator=horizontal ? dy : dx
            next if denominator.abs<0.001
            t=((horizontal ? last[1]-a[1] : last[0]-a[0])/denominator)
            next unless t.between?(0.0,1.0)
          end
          target=[a[0]+t*dx,a[1]+t*dy]
          next if !@points.empty? && Math.hypot(target[0]-@points.last[0],target[1]-@points.last[1])<0.01
          next if Math.hypot(target[0]-point[0],target[1]-point[1])>25
          pixels=screen.call(target).distance(screen.call(point))
          next if pixels>10
          [pixels,target]
        end
        selected=choices.min_by(&:first)
        return point unless selected
        @snap_reference=selected.last;@snap_label='Adjoining floor edge'
        selected.last
      end
      def onMouseMove(_flags,x,y,view)
        return if @pending
        @ip.pick(view,x,y)
        unless @ip.valid?
          @current=nil;@snap_reference=nil;@snap_label=nil;view.invalidate;return
        end
        raw=@ip.position;@current=constrained([raw.x.to_mm,raw.y.to_mm]);@hover_level=raw.z.to_mm
        unless @points.empty?
          references=@points[0...-1].map(&:dup)+@snap_points
          references<<[raw.x.to_mm,raw.y.to_mm] if @ip.vertex
          @current=snapped(@current,references,view)
        end
        @current=snapped_floor_edge(@current,view) if %i[slab timber].include?(@kind)
        unless @points.empty?
          a=@points.last;Sketchup.vcb_value=MeasurementUnits.format_length_mm(Math.hypot(@current[0]-a[0],@current[1]-a[1]))
        end
        view.tooltip=@snap_label || (@kind==:zone ? '90-degree room zone' : '90-degree floor outline')
        view.invalidate
      end
      def onLButtonDown(_flags,x,y,view)
        return if @pending
        onMouseMove(_flags,x,y,view);return unless @current
        @level ||= @hover_level
        accept_point(@current)
        view.invalidate
      end
      def accept_point(v)
        return if !@points.empty? && Math.hypot(v[0]-@points.last[0],v[1]-@points.last[1])<0.01
        if @points.size>=3 && Math.hypot(v[0]-@points.first[0],v[1]-@points.first[1])<0.001
          finish
        else
          @points<<v.dup;@current=v.dup;@snap_reference=nil;@snap_label=nil;Sketchup.vcb_value=''
        end
      end
      def onUserText(text,view)
        return if @pending
        return finish if text.strip.empty?
        raise ArgumentError,'Place the first corner and aim along the next edge before entering its length.' if @points.empty? || !@current
        length=MeasurementUnits.parse_length_mm(text)
        raise ArgumentError,'Enter a positive finite length, optionally including explicit units.' unless length.finite? && length>0
        a=@points.last;dx=@current[0]-a[0];dy=@current[1]-a[1];distance=Math.hypot(dx,dy)
        raise ArgumentError,'Move the pointer along the intended direction before entering a length.' if distance<0.001
        accept_point([a[0]+dx/distance*length,a[1]+dy/distance*length]);view.invalidate
      rescue ArgumentError=>e
        UI.messagebox(e.message)
      end
      # Screen-space overlay stays legible over faces at oblique camera angles.
      # Only the preview is projected; snapping and stored geometry remain in mm.
      def screen_overlay(view,mode,points)
        view.draw2d(mode,points.map{|p|s=view.screen_coords(p);Geom::Point3d.new(s.x,s.y,0)})
      end
      def screen_markers(view,points,size,color)
        view.line_stipple=''
        points.each do |p|
          s=view.screen_coords(p);h=size/2.0
          square=[[-h,-h],[h,-h],[h,h],[-h,h]].map{|x,y|Geom::Point3d.new(s.x+x,s.y+y,0)}
          view.line_width=4;view.drawing_color='white';view.draw2d(GL_LINE_LOOP,square)
          view.line_width=2;view.drawing_color=color;view.draw2d(GL_LINE_LOOP,square)
        end
      end
      def draw(view)
        @ip.draw(view) if @ip.valid?
        p=@points.map{|x,y|Geom::Point3d.new(x.mm,y.mm,@level.mm)}
        p<<Geom::Point3d.new(@current[0].mm,@current[1].mm,@level.mm) if @current && @level
        if p.size>1
          view.line_stipple='';view.line_width=7;view.drawing_color='white';screen_overlay(view,GL_LINE_STRIP,p)
          view.line_width=3;view.drawing_color='navy';screen_overlay(view,GL_LINE_STRIP,p)
          view.drawing_color=(p[-1].y-p[-2].y).abs<0.001.mm ? 'firebrick' : 'forestgreen'
          view.line_width=4;screen_overlay(view,GL_LINES,p.last(2))
        end
        corners=@points.map{|x,y|Geom::Point3d.new(x.mm,y.mm,@level.mm)}
        screen_markers(view,corners,7,'navy') unless corners.empty?
        if @snap_reference && @current && @level
          reference=Geom::Point3d.new(@snap_reference[0].mm,@snap_reference[1].mm,@level.mm)
          target=Geom::Point3d.new(@current[0].mm,@current[1].mm,@level.mm)
          view.drawing_color='purple';view.line_width=2;view.line_stipple='-'
          screen_overlay(view,GL_LINES,[reference,target]) if reference.distance(target)>0.01.mm
          view.line_stipple='';screen_markers(view,[reference,target],11,'purple')
          view.draw_text(view.screen_coords(target),@snap_label)
        end
        if p.size>1
          length=p[-2].distance(p[-1]).to_mm
          view.draw_text(view.screen_coords(Geom.linear_combination(0.5,p[-2],0.5,p[-1])),"#{MeasurementUnits.format_length_mm(length)}") if length>0.01
        end
        screen_markers(view,[p.first],9,'green') if @points.size>=3
      end
      # Length submission also uses Enter: never finish from onKeyDown.
      def onKeyDown(_key,_repeat,_flags,_view);false;end
      def onReturn(_view);finish;end
      def onCancel(_reason,view)
        if @points.any?
          @points.pop;@current=@points.last&.dup;@snap_reference=nil;@snap_label=nil;Sketchup.vcb_value=''
          item=@kind==:zone ? 'zone' : 'slab'
          Sketchup.status_text=@points.empty? ? "Last #{item} corner removed. Click a new starting point; Esc again exits." : "Last #{item} corner removed. Continue tracing; Esc removes another corner."
        else
          @on_cancel.call if @on_cancel
          Sketchup.active_model.select_tool(nil)
        end
        view.invalidate
      end
      def closed_outline
        raise ArgumentError,'Draw at least three corners before closing.' if @points.size<3
        raise ArgumentError,'The last corner is not aligned with the start. Add the next 90-degree return before closing.' unless aligned?(@points.last,@points.first)
        FloorOutline.validate(@points)
      end
      def finish
        return if @pending
        p=closed_outline;@pending=true;@completed=true;m=Sketchup.active_model
        UI.start_timer(0.1,false) do
          next unless Sketchup.active_model==m
          m.select_tool(nil)
          @on_finish ? @on_finish.call(p,@level) : FloorInput.configure(@kind,@type,p,@level)
        end
      rescue ArgumentError=>e
        UI.messagebox(e.message)
      end
    end
  end
end
