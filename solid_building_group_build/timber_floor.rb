# frozen_string_literal: true
require_relative 'measurement_units'
require_relative 'floor_sheets'
require_relative 'floor_openings'
require_relative 'storey_shift'
require_relative 'floor_library'
module SolidBuildingGroupBuild
  module TimberFloor
    extend self
    D='solid_building_group_build'
    TYPES=['Engineered joist floor','Bearer and joist floor','Balcony bearer and joist'].freeze
    TYPE_LABELS={TYPES.first=>'Cassette floor system',TYPES[1]=>'Bearer and joist floor',TYPES.last=>'Balcony bearer and joist'}.freeze
    BALCONY_DEFAULT={'type'=>'Balcony bearer and joist','joist_depth'=>190.0,'rim_depth'=>190.0,
      'bearer_depth'=>190.0,'sheet'=>19.0,'sheet_drop'=>70.0,'tile'=>10.0,'adhesive'=>5.0,
      'timber_grade'=>'Exterior-suitable treated LVL — grade and sizing to engineer'}.freeze
    DEFAULT={'type'=>TYPES.first,'direction'=>'Y','joist_depth'=>331.0,'joist_width'=>45.0,'spacing'=>450.0,
      'rim_width'=>45.0,'rim_depth'=>331.0,'sheet'=>19.0,'flange'=>39.0,'web'=>9.0,
      'bearer_width'=>90.0,'bearer_depth'=>140.0,'bearer_spacing'=>1800.0,'show_sheet'=>true}.freeze

    def display_type(type);TYPE_LABELS.fetch(type,type);end
    def canonical_type(label);TYPE_LABELS.key(label) || label;end

    def validate_joist_fit(s)
      if s['flange'] * 2 >= s['joist_depth']
        raise ArgumentError, "Flange thickness #{MeasurementUnits.format_length_mm(s['flange'])} must be less than half the joist depth #{MeasurementUnits.format_length_mm(s['joist_depth'])}."
      end
      if s['web'] >= s['joist_width']
        raise ArgumentError, "Web thickness #{MeasurementUnits.format_length_mm(s['web'])} must be less than joist width #{MeasurementUnits.format_length_mm(s['joist_width'])}."
      end
      if s['rim_depth'] > s['joist_depth']
        raise ArgumentError, "Perimeter depth #{MeasurementUnits.format_length_mm(s['rim_depth'])} exceeds joist depth #{MeasurementUnits.format_length_mm(s['joist_depth'])}. Review both depth fields."
      end
      true
    end

    def depth_edit(previous, changes)
      result = changes.dup
      if changes.key?('joist_depth') && previous['rim_depth'].to_f == previous['joist_depth'].to_f &&
          (!changes.key?('rim_depth') || changes['rim_depth'].to_f == previous['rim_depth'].to_f)
        result['rim_depth'] = changes['joist_depth']
      end
      result
    end

    def build(model,wall,values={})
      return build_polygon(model,wall,values) if values['outline_mm']
      if wall && !values['footprint'] && values['type']!=TYPES.last
        raise ArgumentError,'Exit group editing and use an untransformed wall boundary.' if model.active_path || !Generators.wall_container_axes_valid?(wall)
        path=SegmentWalls.path(wall,:frame_outer)
        raise ArgumentError,'Floor wall boundary must be closed and level.' unless path.size>=4 && path.first.distance(path.last).to_mm<0.01 && path.all?{|v|(v.z-path.first.z).to_mm.abs<0.01}
        p=FloorOutline.validate(path[0...-1].map{|v|[v.x.to_mm,v.y.to_mm]});r=FloorOutline.bounds(p)
        rectangular=p.size==4 && p.all?{|x,y|[r[0],r[2]].include?(x) && [r[1],r[3]].include?(y)}
        unless rectangular
          heights=(0...path.size-1).map{|i|s=SegmentWalls.parameters(wall,i);raise ArgumentError,'Floor requires level standard wall tops.' unless s['top_profile']=='standard';s['wall_height_mm'].to_f}
          raise ArgumentError,'Wall top heights differ.' if heights.max-heights.min>0.01
          return build_polygon(model,wall,values.merge('outline_mm'=>p,'bearing_level'=>values.fetch('bearing_level',path.first.z.to_mm+heights.first)))
        end
      end
      balcony=values['type']==TYPES.last
      s=DEFAULT.merge(balcony ? BALCONY_DEFAULT : {}).merge(values)
      DEFAULT.each{|k,v|if v.is_a?(Numeric);s[k]=Float(s[k]);raise ArgumentError,"Invalid #{k}" unless s[k].finite? && s[k]>0;end}
      raise ArgumentError,'Unknown floor type or direction.' unless TYPES.include?(s['type']) && %w[X Y].include?(s['direction'])
      validate_joist_fit(s)
      SlabTool.rectangle(wall) unless balcony && s['footprint']
      points=SegmentWalls.path(wall,:frame_outer)
      heights=(0...points.size-1).map{|i|p=SegmentWalls.parameters(wall,i);raise ArgumentError,'Floor needs level framed perimeter walls.' unless p['frame_type'] && p['top_profile']=='standard';p['wall_height_mm'].to_f}
      raise ArgumentError,'Wall tops must have matching heights.' unless heights.max-heights.min<0.01
      r=s['footprint'] || [points.map(&:x).min.to_mm,points.map(&:y).min.to_mm,points.map(&:x).max.to_mm,points.map(&:y).max.to_mm]
      base=s.fetch('bearing_level',points.first.z.to_mm+heights.first)
      s.merge!('footprint'=>r,'bearing_level'=>base)
      bearer=s['type']!=TYPES.first
      if balcony
        %w[sill_level sheet_drop tile adhesive].each{|k|s[k]=Float(s.fetch(k));raise ArgumentError,"Invalid #{k}" unless s[k].finite?}
        raise ArgumentError,'Finish allowance must leave at least 50mm below the sill.' unless s['tile']>=0 && s['adhesive']>=0 && s['sheet_drop']-s['tile']-s['adhesive']>=50
        raise ArgumentError,'19mm balcony FC sheets require joists no more than 450mm apart.' unless s['sheet']==19 && s['spacing']<=450
        base=s['sill_level']-s['sheet_drop']-s['sheet']-s['joist_depth']
        s['bearing_level']=base
      end
      raise ArgumentError,'Invalid footprint.' unless r.length==4 && r.all?{|v|v.is_a?(Numeric)&&v.finite?} && r[2]>r[0]+2*s['rim_width'] && r[3]>r[1]+2*s['rim_width']
      holes=s.fetch('stair_openings',[]).map{|h|h.fetch('rect').map{|v|Float(v)}}
      raise 'Stair cuts in bearer floors need a separate support design' if bearer && !holes.empty?
      holes.each{|h|raise 'Opening must be finite and inside the floor perimeter with 90mm trimmer clearance' unless h.length==4 && h.all?(&:finite?) && h[0]>r[0]+90 && h[1]>r[1]+90 && h[2]<r[2]-90 && h[3]<r[3]-90 && h[2]>h[0] && h[3]>h[1]}
      frame_holes=holes.map{|h|[h[0]-90,h[1]-90,h[2]+90,h[3]+90]}
      bottom=base+(bearer && !balcony ? s['bearer_depth'] : 0);top=bottom+s['joist_depth'];rw=s['rim_width']
      raise ArgumentError,'Perimeter depth cannot exceed joist depth in this prototype.' if s['rim_depth']>s['joist_depth']
      raise ArgumentError,'Too many framing members; increase spacing.' if [r[2]-r[0],r[3]-r[1]].max/[s['spacing'],s['bearer_spacing']].min>250
      g=model.entities.add_group;g.name="SB Upper floor — #{display_type(s['type'])} (engineering review)";g.layer=model.layers['SB_FLOORS'] || model.layers.add('SB_FLOORS')
      rec=LibraryAdapter.texture_materials.find{|v|v['name']=="#{s['rim_depth'].round}x#{rw.round} H2 LVL Timber Structural"} || LibraryAdapter.framing_section(s['rim_depth'],rw,family:'LVL')
      timber=Catalogue.library_material(model,rec && rec['id'],'SB Floor LVL',[181,142,92])
      if balcony
        timber=Catalogue.material(model,'SB Balcony treated LVL — provisional',[181,142,92])
        g.name='SB Balcony — LVL and 19mm FC (engineering review)'
        g.layer=model.layers['SB_BALCONIES'] || model.layers.add('SB_BALCONIES')
      end
      box=->(name,tag,rect,z0,z1,mat){FloorOpenings.subtract(rect,frame_holes).each{|piece|SlabTool.prism(g,name,tag,piece,z0,z1,mat)}}
      # Non-overlapping perimeter members, flush at the joist tops.
      [[r[0],r[1],r[2],r[1]+rw],[r[0],r[3]-rw,r[2],r[3]],
       [r[0],r[1]+rw,r[0]+rw,r[3]-rw],[r[2]-rw,r[1]+rw,r[2],r[3]-rw]].each_with_index{|rect,i|box.call("LVL perimeter #{i+1}",(balcony ? 'SB_BALCONIES' : 'SB_FLOOR_RIM'),rect,top-s['rim_depth'],top,timber)}
      along_y=s['direction']=='Y'
      a0,a1=along_y ? [r[0]+rw,r[2]-rw] : [r[1]+rw,r[3]-rw]
      b0,b1=along_y ? [r[1]+rw,r[3]-rw] : [r[0]+rw,r[2]-rw]
      width=s['joist_width'];centres=[];pos=a0+width/2
      while pos<=a1-width/2+0.01;centres<<pos;pos+=s['spacing'];end
      centres<<a1-width/2 if centres.empty? || a1-width/2-centres.last>width
      centres.each_with_index do |c,i|
        rect=along_y ? [c-width/2,b0,c+width/2,b1] : [b0,c-width/2,b1,c+width/2]
        if bearer
          box.call("Joist #{i+1}",(balcony ? 'SB_BALCONIES' : 'SB_FLOOR_JOISTS'),rect,bottom,top,timber)
        else
          spans=FloorOpenings.subtract(rect,frame_holes)
          spans.each do |part|
          start_b=along_y ? part[1] : part[0];end_b=along_y ? part[3] : part[2]
          # Joists crossing a hole are interrupted across their full width.
          next if (along_y ? part[2]-part[0] : part[3]-part[1])<width-0.01
          member=g.entities.add_group;member.name="I-joist #{i+1} — generic #{s['joist_depth'].round}x#{width.round}";member.layer=model.layers['SB_FLOOR_JOISTS'] || model.layers.add('SB_FLOOR_JOISTS')
          w=width/2;v=s['web']/2;f=s['flange'];h=s['joist_depth']
          profile=[[-w,0],[w,0],[w,f],[v,f],[v,h-f],[w,h-f],[w,h],[-w,h],[-w,h-f],[-v,h-f],[-v,f],[-w,f]]
          face=member.entities.add_face(profile.map{|u,z|p=along_y ? [c+u,start_b,bottom+z] : [start_b,c+u,bottom+z];p.map(&:mm)})
          axis=along_y ? Y_AXIS : X_AXIS;face.reverse! if face.normal.dot(axis)<0;face.pushpull((end_b-start_b).mm)
          member.entities.grep(Sketchup::Face).each{|p|p.material=timber;p.back_material=timber}
          raise 'Invalid joist solid' unless member.manifold?
          end
        end
      end
      # One editable prototype blocking row, cut to clear joist flanges.
      centres.each_cons(2).with_index do |(a,b),i|
        middle=(b0+b1)/2
        rect=along_y ? [a+width/2,middle-rw/2,b-width/2,middle+rw/2] : [middle-rw/2,a+width/2,middle+rw/2,b-width/2]
        box.call("Blocking #{i+1}",(balcony ? 'SB_BALCONIES' : 'SB_FLOOR_BLOCKING'),rect,bottom,top,timber)
      end
      if bearer && !balcony
        p=b0;last=b1-s['bearer_width'];positions=[]
        while p<=last;positions<<p;p+=s['bearer_spacing'];end
        positions<<last if positions.empty? || last-positions.last>s['bearer_width']
        positions.each_with_index{|v,i|rect=along_y ? [r[0],v,r[2],v+s['bearer_width']] : [v,r[1],v+s['bearer_width'],r[3]];box.call("Bearer #{i+1}",'SB_FLOOR_BEARERS',rect,base,bottom,timber)}
      end
      FloorSheets.build(model,g,s,r,top+FloorConstruction.sheeting_offset(s),centres)
      if balcony
        tile=Catalogue.material(model,'SB Balcony tile allowance',[170,169,163])
        glue=Catalogue.material(model,'SB Balcony adhesive allowance',[145,145,140])
        SlabTool.prism(g,'Tile adhesive — 5mm allowance','SB_BALCONY_FINISHES',r,top+s['sheet'],top+s['sheet']+s['adhesive'],glue) if s['adhesive']>0
        SlabTool.prism(g,'Balcony tile finish allowance','SB_BALCONY_FINISHES',r,top+s['sheet']+s['adhesive'],top+s['sheet']+s['adhesive']+s['tile'],tile) if s['tile']>0
        g.set_attribute(D,'finished_surface_mm',top+s['sheet']+s['adhesive']+s['tile'])
      end
      holes.each_with_index do |h,i|
        [[h[0]-90,h[1]-90,h[0],h[3]+90],[h[2],h[1]-90,h[2]+90,h[3]+90],
         [h[0],h[1]-90,h[2],h[1]],[h[0],h[3],h[2],h[3]+90]].each do |rect|
          trim=SlabTool.prism(g,"Stair opening #{i+1} LVL trimmer — engineering allowance",'SB_FLOOR_OPENING_TRIMMERS',rect,bottom,top,timber)
          trim.set_attribute(D,'requires_engineering_review',true)
        end
      end
      {'kind'=>'floor','timber_floor_spec'=>s.to_json,'host_wall_pid'=>wall.persistent_id,'floor_top_mm'=>top+s['sheet'],
       'requires_engineering_review'=>true,'support_status'=>'Span/support design and connections not verified; prototype only',
       'i_profile_status'=>'Generic editable cross-section; not a certified proprietary product',
       'wet_area_recesses'=>false}.each{|k,v|g.set_attribute(D,k,v)}
      FloorLibrary.apply_materials(model,g,s)
      BuildingContext.stamp(g,s.slice('unit_id','level_id')) if defined?(BuildingContext)
      g
    end

    def rebuild_placement(previous, proposed)
      side=previous['placement_side']
      return nil unless %w[Above Below].include?(side)
      reference=Float(previous.fetch('placement_reference_mm'))
      raise ArgumentError,'Invalid saved floor placement level.' unless reference.finite?
      depth=FloorConstruction.thickness(:timber,proposed)
      {'placement_side'=>side,'placement_reference_mm'=>reference,
       'bearing_level'=>side=='Above' ? reference : reference-depth}
    end

    def replace(model,old,spec,sync_wall_drop:true)
      placement=old.transformation
      translation_only=placement.to_a.each_with_index.all?{|value,index|[12,13,14].include?(index) || (value-Geom::Transformation.new.to_a[index]).abs<1.0e-9}
      raise ArgumentError,'Exit editing and remove scaling or rotation before editing the floor.' if model.active_path || !translation_only
      wall=model.entities.grep(Sketchup::Group).find{|g|g.persistent_id==old.get_attribute(D,'host_wall_pid')}
      previous=JSON.parse(old.get_attribute(D,'timber_floor_spec'))
      raise ArgumentError,'Host wall not found.' unless wall || previous['outline_mm']
      merged=previous.merge(depth_edit(previous,spec))
      alignment_changed=%w[outline_mm floor_source_outline_mm floor_frame_outline_mm floor_alignment floor_edge_offset_mm].any?{|key|merged[key]!=previous[key]}
      if alignment_changed && merged['outline_mm'] && (merged['floor_alignment'] || merged['floor_edge_offset_mm'])
        linked=merged['floor_alignment']=='drawn' ? [] : FloorConstruction.frame_walls(model,merged,wall ? [wall] : [])
        merged['outline_mm']=FloorConstruction.aligned_outline(merged,merged['outline_mm'],linked)
      end
      anchored=rebuild_placement(merged,merged)
      shift=StoreyShift.prepare(model,old,previous,merged) if sync_wall_drop && !anchored
      merged.merge!(shift['context']) if shift
      bearer=merged['type']!=TYPES.first
      thickness=merged['joist_depth'].to_f+merged['sheet'].to_f+(bearer ? merged['bearer_depth'].to_f : 0.0)
      floor_top=old.get_attribute(D,previous['layer_stack'] ? 'floor_structure_top_mm' : 'floor_top_mm').to_f
      merged['bearing_level']=shift ? floor_top-StoreyShift.floor_depth(previous) : floor_top-thickness
      merged.merge!(anchored) if anchored
      floor_top=merged['bearing_level']+thickness if anchored
      floor_top+=shift['delta'] if shift
      level_id=old.get_attribute(D,'level_id');level_name=old.get_attribute(D,'level_name')
      scene_visibility=model.pages.map { |page| [page,page.get_drawingelement_visibility(old)] }
      g=build(model,wall,merged)
      g.transformation=placement
      g.layer=old.layer;g.hidden=old.hidden?
      scene_visibility.each { |page,visible| page.set_drawingelement_visibility(g,visible) }
      g.set_attribute(D,'level_id',level_id) if level_id
      g.set_attribute(D,'level_name',level_name) if level_name
      unit_id=merged['unit_id'] || old.get_attribute(D,'unit_id') || previous['unit_id']
      g.set_attribute(D,'unit_id',unit_id) if unit_id
      StoreyShift.apply(model,shift)
      StoreyShift.refit_stairs(model,shift,g)
      sync_external_finish_drop(model,g,floor_top+placement.origin.z.to_mm,level_id) if sync_wall_drop && merged['type']!=TYPES.last
      model.entities.grep(Sketchup::Group).select{|v|v.get_attribute(D,'stair_spec_json')}.each do |stair|
        p=JSON.parse(stair.get_attribute(D,'stair_spec_json'))
        if p['host_floor_pid']==old.persistent_id
          p['host_floor_pid']=g.persistent_id;stair.set_attribute(D,'stair_spec_json',p.to_json)
        end
      end
      model.selection.clear
      model.entities.erase_entities(old)
      if defined?(TraceSetup) && [previous['type'], merged['type']].include?('Balcony bearer and joist')
        TraceSetup.refresh_stale_adjacent_balconies(model)
      end
      model.selection.add(g)
      g
    end

    def sync_external_finish_drop(model,floor,floor_top,level_id=nil)
      # Outdoor balconies do not own the storey's external wall finishes.
      spec=JSON.parse(floor.get_attribute(D,'timber_floor_spec','{}'))
      return nil if spec['type']==TYPES.last
      depth=floor_top-floor.bounds.min.z.to_mm
      unit=BuildingContext.inherited(model,floor)['unit_id'].to_s
      unit='' if unit=='all'
      outline=Array(spec['outline_mm']).map do |x,y|
        point=Geom::Point3d.new(x.mm,y.mm,0).transform(floor.transformation)
        [point.x.to_mm,point.y.to_mm]
      end
      walls=model.entities.grep(Sketchup::Group).select do |candidate|
        next false unless candidate.get_attribute(D,'kind')=='wall'
        wall_unit=BuildingContext.inherited(model,candidate)['unit_id'].to_s
        wall_unit='' if wall_unit=='all'
        next false unless wall_unit==unit
        candidate_level=candidate.get_attribute(D,'external_envelope_level_id')
        level_id ? candidate_level.to_s==level_id.to_s : (candidate.transformation.origin.z.to_mm-floor_top).abs<1.0
      end
      walls.each do |candidate|
        records=SegmentWalls.records(candidate);changed=false
        frame=SegmentWalls.path(candidate,:frame_outer) if outline.length>=3
        records.each do |index,parameters|
          next if SegmentWalls.profile(candidate,index.to_i)[:masonry_leaves_mm]
          next unless parameters['classification']=='external'
          if frame
            a,b=frame[index.to_i,2]
            next unless a && b && FloorOutline.contains?(outline,[(a.x.to_mm+b.x.to_mm)/2,(a.y.to_mm+b.y.to_mm)/2])
          end
          parameters['external_finish_down_mm']=depth
          changed=true
        end
        next unless changed
        candidate.set_attribute(D,'segment_parameters_json',records.to_json)
        Generators.rebuild_wall(model,candidate)
      end
      depth
    end

    def edit(old,reactivate_pencil=false)
      unless old.get_attribute(D,'timber_floor_spec');UI.messagebox('Legacy floor: rebuild with the new upper-floor tool before editing.');return;end
      if reactivate_pencil
        action=UI.inputbox(['Floor action'],['Edit floor construction'],['Edit floor construction|Edit floor footprint|Cut stair void in floor'],'SBG Pencil — floor');return unless action
        return start_footprint_edit(old) if action.first=='Edit floor footprint'
        return start_stair_void(old) if action.first=='Cut stair void in floor'
      end
      s=JSON.parse(old.get_attribute(D,'timber_floor_spec'))
      labels=TYPES.map{|type|display_type(type)}
      choice=UI.inputbox(['Floor construction'],[display_type(s['type'])],[labels.join('|')],'SBG Edit upper floor');return unless choice
      chosen_type=canonical_type(choice.first)
      if chosen_type!=TYPES.last && s['type']!=TYPES.last
        return FloorLibrary.show(kind: :timber,spec:s.merge('type'=>chosen_type,'floor_current_depth_mm'=>FloorConstruction.thickness(:timber,s))) do |configured|
          raise ArgumentError,'The selected floor is no longer available.' unless old.valid?
          SolidBuildingGroupBuild.with_operation('SBG edit upper floor'){|m|replace(m,old,configured)}
          ToolPalette.edit if reactivate_pencil
        end
      end
      keys=%w[direction joist_depth joist_width spacing rim_depth rim_width sheet show_sheet]
      labels=['Joist direction','Joist depth (mm)','Joist width (mm)','Joist centres (mm)','Perimeter depth (mm)','Perimeter width (mm)','Sheet thickness (mm)','Show floor sheeting']
      if chosen_type!=TYPES.first
        keys+=%w[bearer_depth bearer_width bearer_spacing];labels+=['Bearer depth (mm)','Bearer width (mm)','Bearer spacing (mm)']
      else
        keys+=%w[flange web];labels+=['Generic flange thickness (mm)','Generic web thickness (mm)']
      end
      if chosen_type==TYPES.last
        keys+=%w[sill_level sheet_drop tile adhesive];labels+=['Door sill level (model mm)','Sill to FC sheet top (mm)','Tile allowance (mm)','Adhesive allowance (mm)']
      end
      defaults=keys.map{|k|k=='show_sheet' ? (s[k] ? 'Yes' : 'No') : s[k]}
      lists=keys.map{|k|k=='direction' ? 'X|Y' : k=='show_sheet' ? 'Yes|No' : ''}
      values=MeasurementUnits.inputbox(labels,defaults,lists,'SBG upper floor — structural sizing unverified', lengths: keys.each_index.reject { |index| %w[direction show_sheet].include?(keys[index]) });return unless values
      spec=keys.zip(values).to_h.merge('type'=>chosen_type);spec['show_sheet']=spec['show_sheet']=='Yes'
      model=Sketchup.active_model
      UI.start_timer(0.1,false) do
        if model==Sketchup.active_model && old.valid?
          model.select_tool(nil)
          SolidBuildingGroupBuild.with_operation('SBG edit upper floor'){|m|replace(m,old,spec)}
          ToolPalette.edit if reactivate_pencil
        end
      end
    end

    def start_footprint_edit(floor)
      require_relative 'floor_footprint_edit'
      FloorFootprintEdit.start(floor)
    end

    class FootprintEditTool
      HANDLE_RADIUS=10
      def initialize(floor,outline,on_finish)
        @floor=floor;@points=outline.map(&:dup);@on_finish=on_finish;@hover=nil;@active=nil;@preview=nil
        @z=floor.get_attribute(TimberFloor::D,'floor_top_mm').to_f+2
      end
      def activate
        Sketchup.status_text='Edit floor footprint: drag a cyan square corner. Repeat as needed, then press Enter to rebuild. Esc cancels a drag; Esc again exits without changing the floor.'
        Sketchup.vcb_label='Floor footprint'
      end
      def enableVCB?;false;end
      def screen(view,point)
        value=view.screen_coords(Geom::Point3d.new(point[0].mm,point[1].mm,@z.mm))
        [value.x,value.y]
      end
      def nearest_handle(view,x,y)
        @points.each_index.map{|index|sx,sy=screen(view,@points[index]);[Math.hypot(sx-x,sy-y),index]}.select{|distance,_|distance<=HANDLE_RADIUS+4}.min_by(&:first)&.last
      end
      def plane_point(view,x,y)
        origin,direction=view.pickray(x,y);return unless direction.z.abs>1.0e-9
        point=origin.offset(direction,(@z.mm-origin.z)/direction.z)
        [point.x.to_mm,point.y.to_mm]
      end
      def moved_outline(index,target)
        revised=@points.map(&:dup);previous=(index-1)%revised.length;following=(index+1)%revised.length
        old=@points[index];before=@points[previous];after=@points[following]
        revised[index]=target
        if (before[1]-old[1]).abs<0.01 then revised[previous][1]=target[1] else revised[previous][0]=target[0] end
        if (after[1]-old[1]).abs<0.01 then revised[following][1]=target[1] else revised[following][0]=target[0] end
        FloorOutline.validate(revised)
      end
      def onMouseMove(_flags,x,y,view)
        if @active
          target=plane_point(view,x,y)
          begin @preview=moved_outline(@active,target) if target;rescue ArgumentError;@preview=nil;end
        else
          @hover=nearest_handle(view,x,y)
        end
        view.invalidate
      end
      def onLButtonDown(_flags,x,y,view)
        return if @active
        @hover=nearest_handle(view,x,y);return unless @hover
        @active=@hover;@preview=@points.map(&:dup);view.invalidate
      end
      def onLButtonUp(_flags,x,y,view)
        return unless @active
        onMouseMove(_flags,x,y,view)
        @points=@preview if @preview
        @active=nil;@preview=nil;@hover=nearest_handle(view,x,y);view.invalidate
      end
      def draw_line(view,points,color,width)
        screen_points=points.map{|point|sx,sy=screen(view,point);Geom::Point3d.new(sx,sy,0)}
        view.line_stipple='';view.line_width=width;view.drawing_color=color;view.draw2d(GL_LINE_LOOP,screen_points)
      end
      def draw_square(view,point,color,size=10)
        sx,sy=screen(view,point);half=size/2.0
        square=[[-half,-half],[half,-half],[half,half],[-half,half]].map{|dx,dy|Geom::Point3d.new(sx+dx,sy+dy,0)}
        view.line_width=4;view.drawing_color='white';view.draw2d(GL_LINE_LOOP,square)
        view.line_width=2;view.drawing_color=color;view.draw2d(GL_LINE_LOOP,square)
      end
      def draw(view)
        points=@preview || @points
        draw_line(view,points,'white',7);draw_line(view,points,'cyan',3)
        points.each_index{|index|draw_square(view,points[index],index==(@active || @hover) ? 'orange' : 'cyan',index==(@active || @hover) ? 14 : 10)}
      end
      def onReturn(_view)
        return if @active
        Sketchup.active_model.select_tool(nil)
        @on_finish.call(@points,@z)
      end
      def onKeyDown(_key,_repeat,_flags,_view);false;end
      def onCancel(_reason,view)
        if @active
          @active=nil;@preview=nil;Sketchup.status_text='Corner move cancelled. Drag another square, press Enter to rebuild, or press Esc again to exit.';view.invalidate
        else
          Sketchup.active_model.select_tool(nil);ToolPalette.edit
        end
      end
      def getExtents;@floor.bounds;end
    end

    def opening_outline(record)
      return FloorOutline.validate(record.fetch('outline_mm')) if record['outline_mm']
      FloorOutline.rect(record.fetch('rect').map{|value|Float(value)})
    end

    def opening_trimmer_rects(outline,width=90.0)
      outline.each_index.map do |index|
        a=outline[index];b=outline[(index+1)%outline.length]
        if (a[1]-b[1]).abs<0.01
          x0,x1=[a[0],b[0]].minmax
          b[0]>a[0] ? [x0-width,a[1]-width,x1+width,a[1]] : [x0-width,a[1],x1+width,a[1]+width]
        elsif (a[0]-b[0]).abs<0.01
          y0,y1=[a[1],b[1]].minmax
          b[1]>a[1] ? [a[0],y0-width,a[0]+width,y1+width] : [a[0]-width,y0-width,a[0],y1+width]
        else
          raise ArgumentError,'Every stair-void edge must be horizontal or vertical.'
        end
      end
    end

    def stair_void_outline(points)
      p=FloorOutline.clean(points)
      p=FloorOutline.validate(p)
      raise ArgumentError,'Trace one closed stair-void outline with between 4 and 30 corners.' unless p.size.between?(4,30)
      p.each_index do |index|
        a=p[index];b=p[(index+1)%p.size]
        raise ArgumentError,'Every stair-void edge must be horizontal or vertical.' unless (a[0]-b[0]).abs<0.01 || (a[1]-b[1]).abs<0.01
      end
      raise ArgumentError,'The stair void is too small to frame safely.' if FloorOutline.area(p).abs<40_000
      p
    end

    def start_stair_void(floor)
      model=Sketchup.active_model
      raise ArgumentError,'Exit group editing before cutting a stair void.' if model.active_path
      raise ArgumentError,'Select an unscaled SBG floor.' unless floor.valid? && floor.transformation.identity?
      spec=JSON.parse(floor.get_attribute(D,'timber_floor_spec','{}'))
      raise ArgumentError,'Cut stair void is available only for an engineered-joist cassette floor.' unless spec['type']==TYPES.first && spec['outline_mm']
      raise ArgumentError,'This floor already has a stair void. Edit or remove that opening before adding another.' unless Array(spec['stair_openings']).empty?
      outline=FloorOutline.validate(spec['outline_mm'])
      finish=proc do |points,_level|
        begin
          opening=stair_void_outline(points);floor_parts=FloorOutline.triangles(outline)
          opening_area=FloorOutline.area(opening).abs
          covered=FloorOutline.clip(floor_parts,FloorOutline.triangles(opening)).sum{|part|FloorOutline.area(part)}
          raise ArgumentError,'Keep the complete stair void inside the floor perimeter.' unless (covered-opening_area).abs<0.1
          opening_trimmer_rects(opening).each do |rect|
            expected=(rect[2]-rect[0])*(rect[3]-rect[1])
            actual=FloorOutline.clip(floor_parts,[FloorOutline.rect(rect)]).sum{|part|FloorOutline.area(part)}
            raise ArgumentError,'Keep the stair void and its 90mm trimmer allowance fully inside the floor perimeter.' unless (actual-expected).abs<0.1
          end
          next unless UI.messagebox("Cut this #{opening.size}-edge, #{MeasurementUnits.format_area_m2((opening_area/1_000_000.0))} stair void?\nSheeting and joists will stop at its exact outline, with LVL trimmers on every edge for engineering review.",MB_YESNO)==IDYES
          SolidBuildingGroupBuild.with_operation('SBG cut stair void in floor') do |m|
            replace(m,floor,{'stair_openings'=>[{'id'=>'stair-1','outline_mm'=>opening}]},sync_wall_drop:false)
          end
          ToolPalette.edit
        rescue ArgumentError=>e
          UI.messagebox(e.message)
          ToolPalette.edit
        end
      end
      require_relative 'stair_void_draw'
      model.select_tool(StairVoidDraw.new(outline,finish))
    rescue ArgumentError=>e
      UI.messagebox(e.message)
      ToolPalette.edit
    end

    def start
      m=Sketchup.active_model;walls=m.selection.grep(Sketchup::Group).select{|g|g.get_attribute(D,'kind')=='wall'}
      labels=TYPES.map{|type|display_type(type)}
      choice=UI.inputbox(['Floor construction'],[display_type(TYPES.first)],[labels.join('|')],'SBG Timber floor / balcony');return unless choice
      chosen_type=canonical_type(choice.first)
      if chosen_type==TYPES.last
        door=m.selection.grep(Sketchup::Group).find{|g|g.get_attribute(D,'kind')=='door'}
        host=door && Generators.host_wall_for(m,door)
        host||=walls.first
        unless host;UI.messagebox('Select the balcony door or its host wall first.');return;end
        values=MeasurementUnits.inputbox(['West X (model mm)','South Y (model mm)','Width X (mm)','Depth Y (mm)','Door sill level (model mm)','Joist direction'],[0,0,3390,1220,Generators.wall_points(host).first.z.to_mm,'Y'],['','','','','','X|Y'],'SBG Balcony footprint — editable model coordinates', lengths: [0,1,2,3,4]);return unless values
        x,y,width,depth,sill=values.first(5).map{|v|Float(v)}
        SolidBuildingGroupBuild.with_operation('SBG create balcony'){|model|build(model,host,BALCONY_DEFAULT.merge('footprint'=>[x,y,x+width,y+depth],'sill_level'=>sill,'direction'=>values[5]))}
        return
      end
      if walls.size!=1;UI.messagebox('Select the enclosing rectangular SBG wall run, then choose Upper timber floor.');return;end
      if m.entities.grep(Sketchup::Group).any?{|g|g.get_attribute(D,'kind')=='floor' && g.get_attribute(D,'host_wall_pid')==walls.first.persistent_id};UI.messagebox('An upper floor already exists for this wall. Use Edit.');return;end
      FloorLibrary.show(kind: :timber,spec:DEFAULT.merge('type'=>chosen_type)) do |configured|
        raise ArgumentError,'The selected wall is no longer available.' unless m==Sketchup.active_model && walls.first.valid?
        SolidBuildingGroupBuild.with_operation('SBG create upper floor'){|model|build(model,walls.first,configured)}
      end
    end
  end
end
require_relative 'timber_polygon'
