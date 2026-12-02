# frozen_string_literal: true
require_relative 'measurement_units'
require 'json'
require_relative 'floor_outline'

module SolidBuildingGroupBuild
  module GardenBed
    extend self
    D = 'solid_building_group_build'
    TAG = 'SB_LANDSCAP_GARDEN_BEDS'
    DEFAULTS = {'edging'=>'Rustic steel', 'fill'=>'Mulch', 'height_mm'=>150.0, 'thickness_mm'=>3.0}.freeze

    def landscaping?(entity)
      return false unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
      return true if entity.layer.name.upcase.start_with?('SB_LANDSCAP') || entity.get_attribute(D,'component_category')=='Landscaping' || entity.get_attribute(D,'kind')=='garden_bed'
      return false unless entity.is_a?(Sketchup::ComponentInstance)
      return true if entity.definition.path.tr('\\','/').include?('/Landscaping/')
      names = ComponentBrowser.entries.select { |e| e[:category]=='Landscaping' }.map { |e| e[:name] }
      names.include?(entity.definition.name.sub(/#\d+\z/,''))
    end

    def register(model, entity)
      if entity.get_attribute(D,'kind') == 'driveway'
        entity.layer = TagStandard.ensure_tag(model,'SB_LANDSCAP_DRIVEWAY')
        return entity
      end
      name = entity.get_attribute(D,'kind')=='garden_bed' ? TAG : 'SB_LANDSCAP_COMPONENTS'
      entity.layer = model.layers[name] || model.layers.add(name)
      entity.set_attribute(D,'component_category','Landscaping')
      model.pages.each do |page|
        key = page.get_attribute(D,'scene_key').to_s
        presentation = page.get_attribute(D,'project_model_view')==true
        visible = key=='landscape_plan' || (presentation && TraceViewModes.presentation_mode(model)=='both')
        page.set_visibility(entity.layer,visible)
      end
      entity.hidden = false
      entity.layer.visible = model.pages.selected_page&.get_attribute(D,'scene_key').to_s=='landscape_plan' ||
        (TraceViewModes.presentation_scene?(model.pages.selected_page) && TraceViewModes.presentation_mode(model)=='both')
    end

    def settings(spec = DEFAULTS)
      values = MeasurementUnits.inputbox(['Metal edging', 'Bed fill', 'Edging height (mm)', 'Metal thickness (mm)'],
        [spec['edging'], spec['fill'], spec['height_mm'], spec['thickness_mm']],
        ['Rustic steel|Dark metal','Mulch|Gravel|Soil','',''], 'SBG Garden Bed', lengths: [2,3])
      return unless values
      height, thickness = values.last(2).map { |v| Float(v) }
      raise ArgumentError, 'Enter positive, finite edging dimensions.' unless [height, thickness].all? { |v| v.finite? && v.positive? }
      {'edging'=>values[0], 'fill'=>values[1], 'height_mm'=>height, 'thickness_mm'=>thickness}
    end

    def start(display_rule=nil)
      model = Sketchup.active_model
      raise ArgumentError, 'Leave group editing before placing a garden bed.' if model.active_path
      spec = settings
      spec['component_display_rule']=display_rule if spec && display_rule
      model.select_tool(BoundaryTool.new(spec)) if spec
    rescue ArgumentError => e
      UI.messagebox(e.message)
    end

    def terrain_faces(model)
      roots = model.entities.grep(Sketchup::Group).select { |g| %w[SB_SITE_TERRAIN SB_SITE_PROPOSED_TERRAIN].include?(g.layer.name) }
      proposed = roots.select { |g| g.layer.name == 'SB_SITE_PROPOSED_TERRAIN' }
      roots = proposed unless proposed.empty?
      faces = []
      walk = lambda do |entities, transform|
        entities.each do |e|
          if e.is_a?(Sketchup::Face)
            faces << [e, transform]
          elsif e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
            walk.call(e.is_a?(Sketchup::Group) ? e.entities : e.definition.entities, transform * e.transformation)
          end
        end
      end
      roots.each { |g| walk.call(g.entities, g.transformation) }
      faces
    end

    def ground_point(x, y, faces)
      hits = faces.filter_map do |face, transform|
        local_ray = [Geom::Point3d.new(x.mm, y.mm, 0).transform(transform.inverse), Z_AXIS.transform(transform.inverse)]
        point = Geom.intersect_line_plane(local_ray, face.plane)
        next unless point && [Sketchup::Face::PointInside, Sketchup::Face::PointOnEdge, Sketchup::Face::PointOnVertex].include?(face.classify_point(point))
        point.transform(transform)
      end
      raise ArgumentError, 'The garden boundary extends beyond the site terrain.' if hits.empty?
      hits.max_by(&:z)
    end

    def material(model, name, rgb)
      m = model.materials[name] || model.materials.add(name)
      m.color = Sketchup::Color.new(*rgb)
      m
    end

    def build(model, spec, outline, existing = nil, operation: true)
      polygon = FloorOutline.validate(outline)
      faces = terrain_faces(model)
      raise ArgumentError, 'Site terrain is required for a garden bed.' if faces.empty?
      points = polygon.map { |x,y| ground_point(x,y,faces) }
      h = spec.fetch('height_mm').to_f.mm
      width = spec.fetch('thickness_mm').to_f
      model.start_operation('SBG garden bed', true) if operation
      begin
        bed = model.entities.add_group
        bed.name = 'SBG Garden Bed'
        bed.layer = model.layers[TAG] || model.layers.add(TAG)
        edging = material(model, 'SBG Garden ' + spec['edging'], spec['edging']=='Rustic steel' ? [133,69,40] : [55,58,59])
        fills = {'Mulch'=>[102,79,55], 'Gravel'=>[152,149,140], 'Soil'=>[75,57,40]}
        fill = material(model, 'SBG Garden ' + spec['fill'], fills.fetch(spec['fill']))
        FloorOutline.triangles(polygon).each do |triangle|
          face = bed.entities.add_face(triangle.map { |x,y| ground_point(x,y,faces).offset(Z_AXIS, h-5.mm) })
          raise ArgumentError, 'Unable to build garden fill.' unless face
          face.reverse! if face.normal.z < 0
          face.material = fill; face.back_material = fill
        end
        polygon.each_index do |i|
          a = polygon[i]; b = polygon[(i+1)%polygon.length]
          length = Math.hypot(b[0]-a[0],b[1]-a[1])
          nx = -(b[1]-a[1])/length*width; ny = (b[0]-a[0])/length*width
          lower = [points[i],points[(i+1)%points.length],ground_point(b[0]+nx,b[1]+ny,faces),ground_point(a[0]+nx,a[1]+ny,faces)]
          upper = lower.map { |p| p.offset(Z_AXIS,h) }
          quads = [lower.reverse,upper] + 4.times.map { |j| [lower[j],lower[(j+1)%4],upper[(j+1)%4],upper[j]] }
          quads.each do |q|
            [[q[0],q[1],q[2]],[q[0],q[2],q[3]]].each do |triangle|
              f = bed.entities.add_face(triangle)
              raise ArgumentError, 'Unable to build metal edging.' unless f
              f.material = edging; f.back_material = edging
            end
          end
        end
        bed.set_attribute(D,'kind','garden_bed')
        bed.set_attribute(D,'garden_bed_spec_json',spec.merge('outline_mm'=>polygon).to_json)
        register(model,bed) if operation
        ComponentSettings.apply(model,bed,spec['component_display_rule']) if operation && spec['component_display_rule'] && defined?(ComponentSettings)
        existing.erase! if existing && existing.valid?
        model.commit_operation if operation
        if operation
          model.selection.clear; model.selection.add(bed)
        end
        bed
      rescue StandardError
        model.abort_operation if operation
        raise
      end
    end

    def edit(bed)
      spec = JSON.parse(bed.get_attribute(D,'garden_bed_spec_json'))
      values = UI.inputbox(['Action'],['Edit edging and fill'],['Edit edging and fill|Redraw boundary|Refit to terrain'],'SBG Garden Bed')
      return unless values
      if values.first == 'Redraw boundary'
        Sketchup.active_model.select_tool(BoundaryTool.new(spec,bed))
      else
        revised = values.first == 'Refit to terrain' ? spec : settings(spec)
        return unless revised
        revised['component_display_rule']=spec['component_display_rule'] if spec['component_display_rule']
        outline = spec['outline_mm'].map { |x,y| p=Geom::Point3d.new(x.mm,y.mm,0).transform(bed.transformation); [p.x.to_mm,p.y.to_mm] }
        build(Sketchup.active_model,revised,outline,bed)
      end
    rescue StandardError => e
      UI.messagebox(e.message)
    end

    class BoundaryTool
      def initialize(spec,existing=nil)
        @spec=spec; @existing=existing; @points=[]; @input=Sketchup::InputPoint.new; @anchor=Sketchup::InputPoint.new
      end
      def activate
        Sketchup.status_text='Garden bed: click boundary corners; hold Shift to lock the inferred direction. Enter finishes; Escape cancels.'
      end
      def onMouseMove(_flags,x,y,view)
        @anchor.valid? ? @input.pick(view,x,y,@anchor) : @input.pick(view,x,y)
        view.tooltip=@input.tooltip if @input.valid?
        view.invalidate
      end
      def onLButtonDown(_flags,x,y,view)
        onMouseMove(_flags,x,y,view)
        if @input.valid?
          @points << @input.position.clone
          @anchor.copy!(@input)
          view.lock_inference if @shift_locked
          @shift_locked=false
        end
        view.invalidate
      end
      def draw(view)
        @input.draw(view) if @input.valid?
        view.drawing_color='cyan'; view.line_width=view.inference_locked? ? 5 : 3
        view.draw(GL_LINE_STRIP,@points+[@input.position]) if @points.any? && @input.valid?
        if @points.length>=2 && @input.valid?
          view.drawing_color='orange';view.line_width=2;view.line_stipple='-'
          view.draw(GL_LINES,[@input.position,@points.first])
          view.line_stipple=''
        end
        view.draw_points(@points,7,1,'cyan') if @points.any?
      end
      def onKeyDown(key,_repeat,_flags,view)
        if key==CONSTRAIN_MODIFIER_KEY
          if @input.valid? && @anchor.valid? && @input.position.distance(@anchor.position)>0.001.mm && !@shift_locked
            view.lock_inference(@anchor,@input)
            @shift_locked=true
            view.invalidate
          end
          return
        end
        return unless key==13
        raise ArgumentError,'Choose at least three boundary corners.' if @points.length<3
        GardenBed.build(view.model,@spec,@points.map { |p| [p.x.to_mm,p.y.to_mm] },@existing)
        view.model.select_tool(nil)
      rescue StandardError => e
        UI.messagebox(e.message)
      end
      def onKeyUp(key,_repeat,_flags,view)
        return unless key==CONSTRAIN_MODIFIER_KEY && @shift_locked
        view.lock_inference
        @shift_locked=false
        view.invalidate
      end
      def deactivate(view)
        view.lock_inference if @shift_locked
        @shift_locked=false
      end
      def onCancel(_reason,view)
        view.model.select_tool(nil)
      end
    end
  end
end
