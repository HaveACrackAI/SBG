# frozen_string_literal: true
require_relative 'measurement_units'
module SolidBuildingGroupBuild
  module CeilingTool
    extend self
    D='solid_building_group_build'
    def inside?(point,poly)
      x,y=point;hit=false;j=poly.size-1
      poly.each_with_index do |(xi,yi),i|
        xj,yj=poly[j]
        hit=!hit if ((yi>y)!=(yj>y)) && x<(xj-xi)*(y-yi)/(yj-yi)+xi
        j=i
      end
      hit
    end
    def molding_profile(id)
      record = LibraryAdapter.texture_record(id) if id.to_s.start_with?('us.')
      record ||= ProjectLibrary.request('get', 'id'=>id)
      raise ArgumentError, 'Choose a Ceiling Moldings library profile.' unless record && record['category'] == 'Ceiling Moldings'
      points = FloorOutline.validate(record.fetch('profile_outline_mm'))
      raise ArgumentError, 'Molding profile offsets must be nonnegative.' if points.flatten.any?(&:negative?)
      [record, points.map { |depth, drop| [depth, -drop] }]
    end

    def cornices(m,ceiling,s)
      record, selected_profile = molding_profile(s['ceiling_molding_id']) if s['ceiling_molding_id'] && s['ceiling_junction'] != 'Square set'
      old=ceiling.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'role')=='cornice'}
      ceiling.entities.erase_entities(old) unless old.empty?
      top=Float(s['top_mm'])-Float(s.fetch('thickness_mm',10))
      material_name = record && record['country'] == 'US' ? "SBG Trim - #{record.fetch('name')}" : 'SB 90mm coved cornice — painted white'
      mat=Catalogue.material(m,material_name,[236,236,232])
      profile=[[0,0],[0,-90]]+(1..12).map{|i|a=i*Math::PI/24;[90-90*Math.cos(a),-90+90*Math.sin(a)]}
      profile = selected_profile if selected_profile
      label = record ? record.fetch('name') : '90mm coved cornice'
      m.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'kind')=='wall' && Generators.wall_container_axes_valid?(g)}.each do |wall|
        points=Generators.wall_points(wall)
        (0...points.size-1).each do |i|
          p=SegmentWalls.parameters(wall,i)
          next unless s.fetch('ceiling_junction',p.fetch('ceiling_junction','Square set'))=='90mm coved cornice'
          next unless (points[i].z.to_mm+p['floor_base_offset_mm'].to_f+p['wall_height_mm'].to_f-Float(s['top_mm'])).abs<1
          sides=p.fetch('cornice_sides',p['classification']=='internal' ? 'Both' : 'Inside')
          (sides=='Both' ? ['Inside','Outside'] : [sides]).each do |side|
            path=SegmentWalls.path(wall,side=='Inside' ? :inner : :outer)
            sign=(wall.get_attribute(D,'external_side')=='Right' ? 1 : -1)*(side=='Inside' ? 1 : -1)
            # Require this entire wall-side run to sit within the ceiling.
            probe=Generators.offset_path(path,sign*1.mm)
            a,b=probe[i],probe[i+1]
            next unless [0.01,0.5,0.99].all?{|q|inside?([a.x.to_mm+(b.x-a.x).to_mm*q,a.y.to_mm+(b.y-a.y).to_mm*q],s['points_mm'])}
            paths=profile.map{|depth,h|Generators.offset_path(path,sign*depth.mm)}
            sections=[i,i+1].map{|j|profile.each_index.map{|k|pt=paths[k][j];Geom::Point3d.new(pt.x,pt.y,(top+profile[k][1]).mm)}}
            g=ceiling.entities.add_group;g.name="#{label} — wall #{i+1} #{side.downcase}";g.layer=m.layers['SB_CORNICES'] || m.layers.add('SB_CORNICES')
            g.entities.add_face(sections.first);g.entities.add_face(sections.last)
            profile.size.times{|k|n=(k+1)%profile.size;g.entities.add_face(sections[0][k],sections[0][n],sections[1][n],sections[1][k])}
            g.entities.grep(Sketchup::Face).each{|f|f.material=mat;f.back_material=mat}
            raise 'Invalid cornice geometry' unless g.manifold?
            g.set_attribute(D,'role','cornice');g.set_attribute(D,'profile',record ? label : 'Generic 90mm cove')
            g.set_attribute(D,'profile_id',record['id']) if record
          end
        end
      end
    end
    def refresh_junctions(m)
      m.entities.grep(Sketchup::Group).select{|g|g.get_attribute(D,'kind')=='ceiling'}.each{|g|cornices(m,g,JSON.parse(g.get_attribute(D,'ceiling_spec_json')))}
    end
    def wall_spec(wall)
      raise 'Exit group editing; moved or scaled wall runs are not supported' unless Generators.wall_container_axes_valid?(wall) && !Sketchup.active_model.active_path
      points=SegmentWalls.path(wall,:inner)
      raise 'Select a closed wall run or draw the ceiling perimeter' unless points.first.distance(points.last).to_mm<0.01
      tops=(0...points.size-1).map{|i|p=SegmentWalls.parameters(wall,i);raise 'Use point placement for shaped wall tops' unless p['top_profile']=='standard';points[i].z.to_mm+p['floor_base_offset_mm'].to_f+p['wall_height_mm'].to_f}
      raise 'Ceiling needs matching wall top levels' if tops.max-tops.min>0.01
      {'points_mm'=>points[0...-1].map{|p|[p.x.to_mm,p.y.to_mm]},'top_mm'=>tops.first,
        'thickness_mm'=>10.0,'lining'=>'Gyprock 10mm Standard','host_wall_pid'=>wall.persistent_id}
    end
    def build(m,s)
      thickness=Float(s.fetch('thickness_mm',10));level=Float(s.fetch('top_mm'))
      raise 'Invalid ceiling dimensions' unless thickness.finite? && thickness.between?(1,50) && level.finite?
      points=FloorOutline.validate(s.fetch('points_mm'));s=s.merge('points_mm'=>points)
      g=m.entities.add_group;g.name="SB Ceiling — #{s.fetch('lining','Gyprock 10mm Standard')}"
      g.layer=m.layers['SB_CEILINGS'] || m.layers.add('SB_CEILINGS')
      lining=g.entities.add_group;lining.name='Ceiling plaster lining';lining.layer=g.layer
      vertices=s['raked_vertices_mm'] ? s['raked_vertices_mm'].map { |x,y,z|[x.mm,y.mm,z.mm] } : points.map{|x,y|[Float(x).mm,Float(y).mm,level.mm]}
      f=lining.entities.add_face(vertices)
      raise 'Invalid ceiling perimeter' unless f && f.area>1 && lining.entities.grep(Sketchup::Face).size==1
      s.fetch('stair_openings',[]).each do |hole|
        a,b,c,d=hole.fetch('rect')
        raise 'Stair opening must be inside ceiling' unless [[a,b],[c,b],[c,d],[a,d]].all?{|v|inside?(v,points)}
        cut=lining.entities.add_face([[a,b],[c,b],[c,d],[a,d]].map{|x,y|[x.mm,y.mm,level.mm]})
        lining.entities.erase_entities(cut)
      end
      unless s.fetch('zone_openings',[]).empty?
        cutters=s['zone_openings'].flat_map { |hole|FloorOutline.triangles(FloorOutline.validate(hole.fetch('points_mm'))) }
        s.fetch('stair_openings',[]).each { |hole|a,b,c,d=hole.fetch('rect');cutters.concat(FloorOutline.triangles([[a,b],[c,b],[c,d],[a,d]])) }
        parts=FloorOutline.subtract(FloorOutline.triangles(points),cutters)
        loops=FloorOutline.union_loops(parts)
        lining.entities.clear!
        loops.select { |poly|FloorOutline.area(poly)>0 }.each { |poly|lining.entities.add_face(poly.map { |x,y|[x.mm,y.mm,level.mm] }) }
        loops.select { |poly|FloorOutline.area(poly)<0 }.each do |poly|
          cut=lining.entities.add_face(poly.map { |x,y|[x.mm,y.mm,level.mm] })
          raise 'Could not form raked ceiling cutout.' unless cut
          lining.entities.erase_entities(cut)
        end
      end
      faces=lining.entities.grep(Sketchup::Face)
      raise 'The raked zone must leave some flat ceiling outside its boundary.' if faces.empty?
      faces.each { |face|face.reverse! if face.normal.z<0;face.pushpull(-thickness.mm) }
      raise 'Invalid ceiling solid' unless lining.manifold?
      mat=Catalogue.library_material(m,s['material_id'],s.fetch('lining','Gyprock 10mm Standard'),[236,236,232])
      lining.entities.grep(Sketchup::Face).each{|v|v.material=mat;v.back_material=mat}
      g.set_attribute(D,'kind','ceiling');g.set_attribute(D,'ceiling_spec_json',s.to_json)
      BuildingContext.stamp(g,s.slice('unit_id','level_id')) if defined?(BuildingContext)
      g.set_attribute(D,'level_id',s['level_id']) if s['level_id']
      cornices(m,g,s)
      if s['ceiling_junction']
        g.layer=TagStandard.ensure_tag(m,'SB_ROOM_CEILINGS')
        g.entities.grep(Sketchup::Group).each { |part|part.layer=TagStandard.ensure_tag(m,part.get_attribute(D,'role')=='cornice' ? 'SB_ROOM_CORNICES' : 'SB_ROOM_CEILINGS') }
        m.pages.each { |page|page.set_drawingelement_visibility(g,TraceViewModes.presentation_scene?(page)) }
        g.hidden=!(TraceViewModes.presentation_scene? && TraceViewModes.presentation_mode(m)=='both')
      end
      g
    end
    def start
      m=Sketchup.active_model
      wall=m.selection.grep(Sketchup::Group).find{|g|g.get_attribute(D,'kind')=='wall'}
      if wall
        spec=wall_spec(wall)
        values=MeasurementUnits.inputbox(['Ceiling lining','Thickness (mm)','Ceiling junction'],['Gyprock 10mm Standard',10,'Square set'],[LibraryAdapter::INTERNAL_LINING_CHOICES.join('|'),'','Square set|90mm coved cornice'],'SBG Ceiling from walls', lengths: [1])
        return unless values
        spec=spec.merge('lining'=>values[0],'thickness_mm'=>values[1],'ceiling_junction'=>values[2],'level_id'=>TraceViewModes.presentation_entity_level(m,wall))
        if m.entities.grep(Sketchup::Group).any?{|g|g.get_attribute(D,'kind')=='ceiling' && JSON.parse(g.get_attribute(D,'ceiling_spec_json'))['host_wall_pid']==wall.persistent_id}
          UI.messagebox('This wall run already has a ceiling. Use Edit.');return
        end
        SolidBuildingGroupBuild.with_operation('SBG ceiling from wall perimeter'){|model|build(model,spec)}
      else
        m.select_tool(Draw.new)
      end
    end
    class Draw
      def initialize;@points=[];@ip=Sketchup::InputPoint.new;end
      def activate;Sketchup.status_text='Ceiling: click inside perimeter corners, Enter to finish; Esc cancels. First point sets height.';end
      def onMouseMove(flags,x,y,view);@ip.pick(view,x,y);@cursor=@ip.position if @ip.valid?;view.invalidate;end
      def onLButtonDown(flags,x,y,view)
        @ip.pick(view,x,y);return unless @ip.valid?
        p=@ip.position;@level ||= p.z.to_mm
        point=Geom::Point3d.new(p.x,p.y,@level.mm)
        if @points.size>=3 && point.distance(@points.first).to_mm<10;finish;else;@points<<point;end
        view.invalidate
      end
      def draw(view)
        @ip.draw(view) if @ip.valid?
        pts=@points.dup;pts<<Geom::Point3d.new(@cursor.x,@cursor.y,@level.mm) if @cursor && @level
        view.drawing_color='blue';view.draw(GL_LINE_STRIP,pts) if pts.size>1
      end
      def onKeyDown(key,repeat,flags,view);finish if key==13;end
      def onCancel(reason,view);Sketchup.active_model.select_tool(nil);end
      def finish
        return if @finishing || @points.size<3
        @finishing=true
        spec={'points_mm'=>@points.map{|p|[p.x.to_mm,p.y.to_mm]},'top_mm'=>@level,'thickness_mm'=>10,'lining'=>'Gyprock 10mm Standard'}
        m=Sketchup.active_model
        UI.start_timer(0.1,false){m.select_tool(nil);SolidBuildingGroupBuild.with_operation('SBG draw ceiling'){|model|CeilingTool.build(model,spec)}}
      end
    end
    class AreaSplitTool
      def initialize(ceiling)
        @ceiling = ceiling
        @model = Sketchup.active_model
        @spec = JSON.parse(ceiling.get_attribute(D, 'ceiling_spec_json'))
      end

      def activate
        Sketchup.status_text = 'Pick two points along the ceiling split line.'
      end

      def onLButtonDown(_flags, x, y, view)
        input = Sketchup::InputPoint.new
        input.pick(view, x, y)
        return unless input.valid?
        point = [input.position.x.to_mm, input.position.y.to_mm]
        unless @first
          @first = point
          Sketchup.status_text = 'Pick the second point on the ceiling split line.'
          return
        end
        require_relative 'ceiling_area_split'
        @pieces = CeilingAreaSplit.split(@spec.fetch('points_mm'), @first, point)
        Sketchup.status_text = 'Press Enter to split the ceiling, or Escape to cancel.'
        view.invalidate
      rescue ArgumentError => error
        Sketchup.status_text = error.message
      end

      def draw(view)
        return unless @pieces
        view.drawing_color = Sketchup::Color.new(0, 168, 198)
        view.line_width = 3
        @pieces.each do |part|
          view.draw(GL_LINE_LOOP, part.map { |x,y| Geom::Point3d.new(x.mm,y.mm,elevation(x,y).mm) })
        end
      end

      def elevation(x, y)
        vertices = @spec['raked_vertices_mm']
        return @spec.fetch('top_mm') unless vertices
        @plane ||= Geom.fit_plane_to_points(vertices.map { |point| Geom::Point3d.new(point) })
        a, b, c, d = @plane
        raise 'The rake does not define a ceiling plane.' if c.abs < 1e-9
        -(a*x + b*y + d) / c
      end

      def onKeyDown(key, _repeat, _flags, _view)
        return false unless key == 13 && @pieces
        raise 'This ceiling has openings that need a separate split detail.' if
          %w[zone_openings stair_openings].any? { |k| Array(@spec[k]).any? }
        raise 'Coved ceilings need an internal seam detail before splitting.' unless @spec.fetch('ceiling_junction','Square set') == 'Square set'
        raise 'Reset the ceiling position before splitting.' unless @ceiling.transformation.identity?
        @model.start_operation('Split ceiling area', true)
        begin
          context = BuildingContext.inherited(@model, @ceiling)
          @pieces.each do |part|
            split_spec = @spec.merge(context).merge('points_mm'=>part, 'ceiling_area_split'=>true)
            if @spec['raked_vertices_mm']
              split_spec['raked_vertices_mm'] = part.map { |x,y| [x,y,elevation(x,y)] }
              split_spec['top_mm'] = split_spec['raked_vertices_mm'].map(&:last).max
            end
            fresh = CeilingTool.build(@model, split_spec)
            BuildingContext.stamp(fresh, context)
            fresh.hidden = @ceiling.hidden?
            @model.pages.each { |page| page.set_drawingelement_visibility(fresh, page.get_drawingelement_visibility(@ceiling)) }
          end
          @ceiling.erase!
          @model.commit_operation
        rescue StandardError
          @model.abort_operation
          raise
        end
        @model.select_tool(nil)
        true
      rescue StandardError => error
        UI.messagebox(error.message)
        true
      end

      def onCancel(_reason, view)
        @model.select_tool(nil)
        view.invalidate
      end
    end

    def edit_area(ceiling)
      answer = UI.inputbox(['Action'], ['Edit ceiling construction'],
        ['Edit ceiling construction|Split ceiling area'], 'SBG Pencil - ceiling')
      return unless answer
      if answer.first == 'Split ceiling area'
        Sketchup.active_model.select_tool(AreaSplitTool.new(ceiling))
      else
        edit(ceiling)
      end
    end

    def edit(old)
      require_relative 'ceiling_construction_panel'
      model = Sketchup.active_model
      spec = JSON.parse(old.get_attribute(D, 'ceiling_spec_json'))
      choices = ZoneStage.ceiling_insulation_choices
      saved = spec['ceiling_insulation_material_id']
      if !saved.to_s.empty? && choices.values.none? { |record| record['id'] == saved }
        choices['Keep saved insulation (library item unavailable)'] = {'id'=>saved}
      end
      current = spec.merge('ceiling_shape'=>spec['raked_vertices_mm'] ? 'Raked' : 'Flat')
      CeilingConstructionPanel.show(current, choices) do |settings|
        raise 'Return to the original ceiling before applying.' unless old.valid? && model == Sketchup.active_model
        raise 'Change ceiling shape from its source area before rebuilding.' unless settings['ceiling_shape'] == current['ceiling_shape']
        junction = settings['ceiling_junction'] == 'Coved' ? '90mm coved cornice' : 'Square set'
        if spec['raked_vertices_mm'] && junction != 'Square set'
          raise 'Raked ceilings currently require a square-set junction.'
        end
        if spec['ceiling_area_split'] && junction != 'Square set'
          raise 'Coved ceilings need an internal seam detail before applying cornice to split areas.'
        end
        lining = settings.fetch('ceiling_layers').first
        updated = spec.merge(settings).merge(BuildingContext.inherited(model,old)).merge(
          'lining'=>lining.fetch('material'), 'material_id'=>lining['material_id'],
          'thickness_mm'=>lining.fetch('thickness_mm'), 'ceiling_junction'=>junction)
        SolidBuildingGroupBuild.with_operation('SBG edit ceiling construction') do
          ZoneCeiling.replace(model, old, updated)
        end
      end
    end

  end
end
