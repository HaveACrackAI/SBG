# frozen_string_literal: true
require 'json'
require_relative 'measurement_units'
require_relative 'fence_run'
require_relative 'floor_outline'

module SolidBuildingGroupBuild
  # Editable level-deck assemblies; dimensions are design inputs, not certification.
  module BalustradeRun
    extend self
    D = 'solid_building_group_build'
    STYLES = ['Aluminium pickets', 'Glass panels'].freeze
    DEFAULTS = {'style'=>STYLES.first, 'height_mm'=>1000.0, 'post_centres_mm'=>1200.0,
      'post_mm'=>50.0, 'rail_mm'=>40.0, 'picket_mm'=>20.0, 'clear_gap_mm'=>90.0,
      'glass_mm'=>10.0, 'bottom_mm'=>80.0}.freeze

    def validate(spec, points)
      s = DEFAULTS.merge(spec.transform_keys(&:to_s))
      raise ArgumentError, 'This balustrade uses an unsupported saved version.' if s['schema'] && s['schema']!=1
      raise ArgumentError, 'Choose aluminium pickets or glass panels.' unless STYLES.include?(s['style'])
      DEFAULTS.keys.reject{|key|key=='style'}.each do |key|
        s[key] = Float(s[key])
        raise ArgumentError, 'Balustrade dimensions must be finite and positive.' unless s[key].finite? && s[key]>0
      end
      raise ArgumentError, 'Post centres must exceed the post width.' unless s['post_centres_mm']>s['post_mm']*3
      raise ArgumentError, 'The selected height leaves no infill space.' unless s['height_mm']>s['bottom_mm']+s['rail_mm']*2
      raise ArgumentError, 'Infill must fit within the posts.' unless [s['glass_mm'],s['picket_mm'],s['rail_mm']].max<=s['post_mm']
      raise ArgumentError, 'Pick two or more deck-edge points.' unless points.is_a?(Array) && points.size.between?(2,100)
      path = points.map do |p|
        raise ArgumentError, 'Each edge point needs X, Y and Z in millimetres.' unless p.is_a?(Array)&&p.size==3
        p.map{|v|n=Float(v);raise ArgumentError,'Invalid deck-edge coordinate.' unless n.finite?;n}
      end
      raise ArgumentError, 'Use a level balcony/deck path; stair rails use the Stair tool.' if path.map(&:last).minmax.then{|a,b|b-a>0.5}
      raise ArgumentError, 'Each edge must be longer than two post widths.' if path.each_cons(2).any?{|a,b|Math.hypot(b[0]-a[0],b[1]-a[1])<=s['post_mm']*2}
      total=path.each_cons(2).sum{|a,b|Math.hypot(b[0]-a[0],b[1]-a[1])}
      if total>100_000 || total/s['post_centres_mm']>200 || (s['style']==STYLES.first && total/(s['picket_mm']+s['clear_gap_mm'])>2000)
        raise ArgumentError, 'This run would create too many parts; split it or increase member spacing.'
      end
      seen = (path.first==path.last ? path[0...-1] : path).map{|p|p.map{|n|n.round(2)}}
      raise ArgumentError, 'The path repeats a corner.' unless seen.uniq.size==seen.size
      raise ArgumentError, 'A closed run needs at least three different corners.' if path.first==path.last && path.size<4
      path.each_cons(3) do |a,b,c|
        if FloorOutline.cross(a,b,c).abs<0.001 && (b[0]-a[0])*(c[0]-b[0])+(b[1]-a[1])*(c[1]-b[1])<0
          raise ArgumentError, 'The path doubles back over itself.'
        end
      end
      path.each_cons(2).with_index do |(a,b),i|
        path.each_cons(2).with_index do |(c,e),j|
          next if j<=i+1 || (i==0 && j==path.size-2 && path.first==path.last)
          if FloorOutline.intersects?(a,b,c,e)
            raise ArgumentError, 'Balustrade edges must not cross.'
          end
        end
      end
      [s,path]
    rescue TypeError
      raise ArgumentError, 'Invalid balustrade dimensions or path.'
    end

    def settings(spec)
      prompts=['Style','Overall height (mm)','Maximum post centres (mm)','Post width (mm)',
        'Rail size (mm)','Picket width (mm)','Maximum clear picket gap (mm)','Glass thickness (mm)','Bottom clearance (mm)']
      keys=DEFAULTS.keys
      values=MeasurementUnits.inputbox(prompts,keys.map{|k|spec.fetch(k,DEFAULTS[k])},[STYLES.join('|')]+Array.new(8,''),'SBG deck / balcony balustrade',lengths:(1..8).to_a)
      return unless values
      spec.merge(keys.zip(values).to_h)
    end

    def choose_finish(spec, &block)
      ProjectLibrary.choose(target:nil,category:'Colours') do |record|
        block.call(spec.merge('colour_id'=>record.fetch('id'),'colour_name'=>record.fetch('name')))
      end
    end

    def start(style=STYLES.first, rule=nil)
      model=Sketchup.active_model
      raise ArgumentError, 'Leave group editing before drawing a balustrade.' if model.active_path
      context=BuildingContext.current(model) || {}
      host=model.selection.grep(Sketchup::Group).find{|g|%w[floor slab].include?(g.get_attribute(D,'kind'))}
      context=BuildingContext.inherited(model,host) if host
      raise ArgumentError, 'Select the deck or its Trace floor before drawing the balustrade.' if context['level_id'].to_s.empty?
      if !TraceViewModes.unit_choices(model).empty? && ['', 'all'].include?(context['unit_id'].to_s)
        raise ArgumentError, 'Select the owning dwelling before drawing its balustrade.'
      end
      spec=settings(DEFAULTS.merge(context).merge('style'=>style,'host_floor_pid'=>host&.persistent_id,'display_rule'=>rule))
      return unless spec
      edges=model.selection.grep(Sketchup::Edge)
      points=FenceRun.chain(edges) if edges.any?
      choose_finish(spec) do |chosen|
        next unless Sketchup.active_model==model
        points ? build(model,chosen,points) : model.select_tool(PathTool.new(chosen))
      end
    rescue StandardError=>error
      UI.messagebox("SBG balustrade: #{error.message}")
    end

    def member(parent, name, a, b, width, bottom, height, material)
      direction=Geom::Vector3d.new((b[0]-a[0]).mm,(b[1]-a[1]).mm,0)
      length=direction.length
      raise ArgumentError,'A balustrade member has no length.' if length<0.1.mm
      direction.normalize!
      normal=Geom::Vector3d.new(-direction.y,direction.x,0)
      group=parent.entities.add_group;group.name=name
      face=group.entities.add_face([[0,-width/2,0],[length.to_mm,-width/2,0],[length.to_mm,width/2,0],[0,width/2,0]].map{|p|p.map(&:mm)})
      raise ArgumentError,'Could not form a balustrade member.' unless face
      face.reverse! if face.normal.z<0
      face.pushpull(height.mm)
      group.entities.grep(Sketchup::Face).each{|f|f.material=f.back_material=material}
      group.transformation=Geom::Transformation.axes(Geom::Point3d.new(a[0].mm,a[1].mm,bottom.mm),direction,normal,Z_AXIS)
      raise ArgumentError,'A balustrade member is not a closed solid.' unless group.manifold?
      group
    end

    def build(model, spec, points, existing=nil, operation:true)
      raise ArgumentError,'Leave group editing first.' if model.active_path
      s,path=validate(spec,points)
      record=LibraryAdapter.texture_record(s['colour_id'])
      raise ArgumentError,'Choose a finish from the Colours library.' unless record && record['category']=='Colours'
      colour=WallLibrary.finish_colour(record)
      raise ArgumentError,'Choose a valid library colour.' unless colour.match?(/\A#[0-9a-f]{6}\z/i)
      if s['host_floor_pid']
        host=model.find_entity_by_persistent_id(s['host_floor_pid'].to_i)
        raise ArgumentError,'The saved deck host is missing or is not a floor/slab.' unless host && %w[floor slab].include?(host.get_attribute(D,'kind'))
        ownership=BuildingContext.inherited(model,host)
        %w[level_id unit_id].each do |key|
          raise ArgumentError,'The balustrade and deck ownership differ.' if ownership[key] && ownership[key]!=s[key]
        end
      end
      if existing
        raise ArgumentError,'Select a top-level SBG balustrade.' unless existing.valid? && existing.parent==model && existing.get_attribute(D,'kind')=='balustrade_run'
      end
      raise ArgumentError,'Record the owning floor before building.' if s['level_id'].to_s.empty?
      model.start_operation('SBG deck / balcony balustrade',true) if operation
      begin
        material=Catalogue.material(model,"SBG Balustrade — #{record['name']} #{colour}",colour.delete_prefix('#').scan(/../).map{|c|c.to_i(16)})
        material.set_attribute(D,'library_material_id',record['id'])
        if s['style']==STYLES.last
          glass=model.materials['SBG Balustrade clear glass']
          unless glass
            appearance=Catalogue::WINDOW_GLASS.fetch('Clear Float')
            glass=Catalogue.material(model,'SBG Balustrade clear glass',appearance[:rgb])
            glass.alpha=appearance[:alpha]
          end
        end
        run=model.entities.add_group;run.name="SBG #{s['style']} balustrade"
        run.name=existing.name if existing && !STYLES.any?{|style|existing.name=="SBG #{style} balustrade"}
        post=s['post_mm'];rail=s['rail_mm'];base=path.first[2];posts={}
        path.each_cons(2) do |a,b|
          dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy);ux=dx/length;uy=dy/length
          bays=(length/s['post_centres_mm']).ceil
          centres=(0..bays).map{|i|[a[0]+dx*i/bays,a[1]+dy*i/bays,base]}
          centres.each do |p|
            key=p.map{|n|n.round(2)}
            next if posts[key]
            posts[key]=member(run,'Aluminium post',[p[0]-post/2,p[1]],[p[0]+post/2,p[1]],post,base,s['height_mm'],material)
          end
          inset=post/2/[ux.abs,uy.abs].max
          centres.each_cons(2) do |p,q|
            left=[p[0]+ux*inset,p[1]+uy*inset];right=[q[0]-ux*inset,q[1]-uy*inset]
            clear=Math.hypot(right[0]-left[0],right[1]-left[1])
            raise ArgumentError,'Post spacing leaves no room for the infill.' if clear<=s['picket_mm']+16
            member(run,'Top rail',left,right,rail,base+s['height_mm']-rail,rail,material)
            member(run,'Bottom rail',left,right,rail,base+s['bottom_mm'],rail,material)
            infill_bottom=base+s['bottom_mm']+rail
            infill_height=s['height_mm']-s['bottom_mm']-rail*2
            if glass
              member(run,'Glass infill',[left[0]+ux*8,left[1]+uy*8],[right[0]-ux*8,right[1]-uy*8],s['glass_mm'],infill_bottom,infill_height,glass)
            else
              count=[((clear-s['clear_gap_mm'])/(s['picket_mm']+s['clear_gap_mm'])).ceil,1].max
              gap=(clear-count*s['picket_mm'])/(count+1)
              raise ArgumentError,'Pickets do not fit between the posts.' if gap<0
              count.times do |i|
                t=gap+i*(s['picket_mm']+gap)
                member(run,'Aluminium picket',[left[0]+ux*t,left[1]+uy*t],[left[0]+ux*(t+s['picket_mm']),left[1]+uy*(t+s['picket_mm'])],s['picket_mm'],infill_bottom,infill_height,material)
              end
            end
          end
        end
        run.set_attribute(D,'kind','balustrade_run')
        BuildingContext.stamp(run,s.slice('level_id','unit_id','host_floor_pid'))
        s.merge!('schema'=>1,'points_mm'=>path,'colour_name'=>record['name'])
        run.set_attribute(D,'balustrade_spec_json',s.to_json)
        run.set_attribute(D,'requires_engineering_review',true)
        rule=existing && ComponentSettings.saved_rule(existing)
        rule ||= s['display_rule'] || ComponentSettings.defaults('Balustrades')
        index=ComponentSettings.storey_index(model,s['level_id'])
        ComponentSettings.apply(model,run,rule,nil,index)
        run.set_attribute(D,'kind','balustrade_run')
        if existing
          model.pages.each{|page|page.set_drawingelement_visibility(run,page.get_drawingelement_visibility(existing))}
          run.hidden=existing.hidden?
          model.entities.erase_entities(existing)
        end
        model.commit_operation if operation
        if operation
          model.selection.clear;model.selection.add(run)
        end
        run
      rescue Exception
        model.abort_operation if operation
        raise
      end
    end

    def edit(run)
      model=Sketchup.active_model
      transform=run.transformation
      unless [transform.xaxis.length,transform.yaxis.length,transform.zaxis.length].all?{|n|(n-1).abs<0.000001} &&
          transform.zaxis.parallel?(Z_AXIS) && transform.zaxis.dot(Z_AXIS)>0
        raise ArgumentError,'Remove scaling or tilt before editing the balustrade dimensions.'
      end
      spec=JSON.parse(run.get_attribute(D,'balustrade_spec_json'))
      updated=settings(spec)
      return unless updated
      path=spec.fetch('points_mm').map{|p|Geom::Point3d.new(*p.map(&:mm)).transform(run.transformation).to_a.map(&:to_mm)}
      finish=UI.inputbox(['Finish'],['Keep current'],['Keep current|Choose library colour'],'Balustrade finish')
      return unless finish
      if finish.first=='Keep current'
        build(model,updated,path,run)
      else
        choose_finish(updated){|chosen|build(model,chosen,path,run) if Sketchup.active_model==model && run.valid?}
      end
    rescue StandardError=>error
      UI.messagebox("SBG balustrade: #{error.message}")
    end

    class PathTool
      def initialize(spec)
        @spec=spec;@points=[];@input=Sketchup::InputPoint.new
      end
      def activate
        Sketchup.status_text='Balustrade: click deck-edge corners at the finished surface. Enter builds; Escape cancels. Leave access openings out of the run.'
      end
      def onMouseMove(_flags,x,y,view)
        @input.pick(view,x,y);view.tooltip=@input.tooltip if @input.valid?;view.invalidate
      end
      def onLButtonDown(flags,x,y,view)
        onMouseMove(flags,x,y,view);@points<<@input.position.clone if @input.valid?;view.invalidate
      end
      def draw(view)
        @input.draw(view) if @input.valid?;view.drawing_color='cyan';view.line_width=3
        view.draw(GL_LINE_STRIP,@points+[@input.position]) if @points.any?&&@input.valid?
      end
      def onKeyDown(key,_repeat,_flags,view)
        return unless key==13
        BalustradeRun.build(view.model,@spec,@points.map{|p|p.to_a.map(&:to_mm)})
        view.model.select_tool(nil)
      rescue StandardError=>error
        UI.messagebox("SBG balustrade: #{error.message}")
      end
      def onCancel(_reason,view)
        view.model.select_tool(nil)
      end
    end
  end
end
