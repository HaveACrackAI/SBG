# frozen_string_literal: true
require 'json'
require 'digest'
require 'uri'
require 'fileutils'
require 'tmpdir'
require 'base64'
require_relative 'architectural_dimensions'
require_relative 'architectural_schedules'
require_relative 'architectural_annotations'
require_relative 'architectural_searchable_labels'

module SolidBuildingGroupBuild
  module ArchitecturalGenerator
    extend self
    D = 'solid_building_group_build'
    REFERENCE = File.expand_path('../../SBG Resources/layout/SBG site calculations - review 12.layout', __dir__)
    SAMPLES = [
      ['A000', 'Drawing register', 'complete', 0],
      ['A001', 'Site plan', 'site_plan', 200],
      ['A002', 'Ground floor plan', 'plan_0', 100],
      ['A003', 'First floor plan', 'plan_1', 100],
      ['A004', 'Roof plan', 'roof_plan', 100],
      ['A005', 'South elevation', 'elevation_Front', 100],
      ['A006', 'North elevation', 'elevation_Rear', 100],
      ['A007', 'West elevation', 'elevation_Left', 100],
      ['A008', 'East elevation', 'elevation_Right', 100],
      ['A009', 'Sections A and B', ['section_A', 'section_B'], 100],
      ['A011', 'Concept Landscape Plan', 'landscape_plan', 200],
      ['A012', 'Site analysis', 'site_analysis', 200],
      ['A013', 'Waste Management Plan', 'site_management', 200],
      ['A014', 'Shadow study - 9 am', 'shadow_9', 200],
      ['A015', 'Shadow study - noon', 'shadow_12', 200],
      ['A016', 'Shadow study - 3 pm', 'shadow_15', 200],
      ['A017', 'Window schedule', nil, 0],
      ['A018', 'Door and opening schedule', nil, 0],
      ['A019', 'Documentation review', nil, 0],
      ['A020', 'External finishes', ['elevation_Front', 'elevation_Rear'], 100],
      ['A022', 'Cut and Fill Plan', 'cut_fill', 200]
    ].freeze

    def box(x, y, width, height)
      ArchitecturalAssets.box(x, y, width, height)
    end

    def text(document, page, value, x, y, width, size = 10, bold = false)
      entity = Layout::FormattedText.new(value.to_s.empty? ? " " : value, box(x, y, width, 8))
      style = Layout::Style.new
      style.font_family = 'Arial Narrow'
      style.font_size = size * ArchitecturalAssets::PAPER_FACTOR
      style.text_bold = bold
      style.text_color = Sketchup::Color.new(0, 0, 0)
      entity.style = style
      document.add_entity(entity, document.layers.find { |l| l.name == 'SBG Notes and Symbols' }, page)
      entity
    end

    def scale_reference_page(page)
      roots = []
      page.entities.each do |entity|
        root = entity
        root = root.group while root.group
        roots << root unless roots.include?(root)
      end
      roots.each { |root| root.transform!(Geom::Transformation2d.scaling(ArchitecturalAssets::PAPER_FACTOR)) }
      # Page#entities enumerates grouped leaf entities, not their Group wrappers.
      page.entities.grep(Layout::FormattedText).each do |entity|
        style = entity.style
        style.font_size *= ArchitecturalAssets::PAPER_FACTOR
        entity.style = style
      end
    end

    def preflight(model)
      raise 'Save the current model before generating drawings.' if model.path.empty? || model.modified? || !File.file?(model.path)
      raise 'The approved SBG drawing reference is missing.' unless File.file?(REFERENCE)
      pages = model.pages.to_a
      keys = pages.map { |p| p.get_attribute(D, 'scene_key') }.compact
      raise 'Duplicate scene keys must be resolved before export.' unless keys.uniq.length == keys.length
      missing = SAMPLES.flat_map { |s| Array(s[2]) } - keys
      raise "Required scenes missing: #{missing.join(', ')}" unless missing.empty?
      job = JSON.parse(model.get_attribute(D, 'job_info_json', '{}'))
      raise 'Project identity is missing; complete Project Settings first.' unless job.dig('project', 'project_name').to_s.length.positive?
      { project: job.fetch('project'), company: job['company'].is_a?(Hash) ? job['company'] : {}, model_sha256: Digest::SHA256.file(model.path).hexdigest,
        reference_sha256: Digest::SHA256.file(REFERENCE).hexdigest }
    end

    def fitting_scale(viewport, model, scene, preferred, number)
      right = scene.camera.direction.cross(scene.camera.up).normalize
      up = right.cross(scene.camera.direction).normalize
      extents = [[Float::INFINITY, -Float::INFINITY], [Float::INFINITY, -Float::INFINITY]]
      count = 0
      walk = lambda do |entities, transform|
        entities.each do |entity|
          next unless entity.is_a?(Sketchup::Drawingelement)
          default_visible = (entity.layer.page_behavior & LAYER_HIDDEN_BY_DEFAULT).zero?
          tag_visible = scene.layers.include?(entity.layer) ? !default_visible : default_visible
          visible = scene.get_drawingelement_visibility(entity)
          next unless tag_visible && visible
          if entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
            walk.call(entity.definition.entities, transform * entity.transformation)
          else
            vertices = case entity
                       when Sketchup::Edge then [entity.start.position, entity.end.position]
                       when Sketchup::Face then entity.outer_loop.vertices.map(&:position)
                       else []
                       end
            vertices.each do |point|
              world = point.transform(transform) - scene.camera.target
              [right, up].each_with_index do |axis, index|
                value = world.dot(axis).to_mm
                extents[index][0] = [extents[index][0], value].min
                extents[index][1] = [extents[index][1], value].max
              end
              count += 1
            end
          end
        end
      end
      # Actual vertices avoid inflated boxes around rotated survey/component groups.
      walk.call(model.entities, Geom::Transformation.new)
      raise "No visible drawing geometry for #{scene.name}." if count.zero?
      spans = extents.map { |low, high| high - low }
      # Keep the original external dimension strings outside the building.
      clearance = %w[A002 A003].include?(number) ? 80 : 8
      [preferred, 200].uniq.select { |scale| [100, 200].include?(scale) }.each do |scale|
        next unless spans[0] / scale + clearance <= viewport.bounds.width * 25.4 &&
                    spans[1] / scale + clearance <= viewport.bounds.height * 25.4
        # Pan only the LayOut view. A larger underlying frame plus a fixed clip
        # keeps the original SketchUp scene/camera intact and the printed scale exact.
        frame = viewport.bounds
        dx = extents[0].sum / 2 / scale / 25.4
        dy = -extents[1].sum / 2 / scale / 25.4
        cx = (frame.upper_left.x + frame.lower_right.x) / 2 - dx
        cy = (frame.upper_left.y + frame.lower_right.y) / 2 - dy
        width = frame.width + 2 * dx.abs
        height = frame.height + 2 * dy.abs
        viewport.untransformed_bounds = Geom::Bounds2d.new(cx-width/2, cy-height/2, width, height)
        viewport.clip_mask = Layout::Rectangle.new(frame)
        viewport.set_attribute('SBG', 'drawing_bottom_mm', (frame.upper_left.y + frame.lower_right.y) * 25.4 / 2 + spans[1] / scale / 2)
        return scale
      end
      raise "#{scene.name} does not fit its A3 drawing area at 1:200 (needs #{(spans[0]/200+clearance).ceil} x #{(spans[1]/200+clearance).ceil} mm). Review the sheet arrangement."
    end

    def footer(document, page, project, number, title, denominator)
      page.entities.grep(Layout::FormattedText).each do |entity|
        x = ArchitecturalAssets.reference_mm(entity.bounds.upper_left.x)
        y = ArchitecturalAssets.reference_mm(entity.bounds.upper_left.y)
        next if y < 378
        value = case
                when x.between?(89, 92) && y.between?(381, 384) then project['project_name'].upcase
                when x.between?(89, 92) && y.between?(389, 392) then [project['job_address'], project['suburb'], project['state'], project['postcode']].reject { |v| v.to_s.empty? }.join(', ')
                when x.between?(89, 92) && y.between?(397, 400) then "CLIENT: #{project['client']}"
                when x.between?(304, 307) && y.between?(381, 384) then title.upcase
                when x.between?(304, 307) && y.between?(390, 393) then denominator.positive? ? "SCALE  1:#{denominator}   |   A3" : "SCALE  AS SHOWN   |   A3"
                when x.between?(304, 307) && y.between?(398, 401) then 'PURPOSE: ARCHITECTURAL DRAFT REVIEW'
                when x.between?(304, 307) && y.between?(405, 409) then "JOB: #{project['reference']} / CHECK: DRAFT"
                when x.between?(512, 515) && y.between?(380, 384) then number
                when x.between?(512, 515) && y.between?(394, 397) then 'REV D01'
                when x.between?(512, 515) && y.between?(403, 407) then Time.now.strftime('%d %b %Y').upcase
                end
        next unless value
        style = entity.style
        entity.plain_text = value
        entity.style = style
      end
    end

    def sample(model, output, replace: false)
      data = preflight(model)
      raise 'The approved reference cannot be replaced.' if File.expand_path(output).casecmp?(File.expand_path(REFERENCE))
      raise 'Replacement was not requested.' if File.exist?(output) && !replace
      document = Layout::Document.open(REFERENCE)
      document.page_info.display_resolution = Layout::PageInfo::RESOLUTION_HIGH
      document.page_info.output_resolution = Layout::PageInfo::RESOLUTION_HIGH
      document.page_info.image_display_resolution = Layout::PageInfo::RESOLUTION_HIGH
      document.page_info.image_output_resolution = Layout::PageInfo::RESOLUTION_HIGH
      document.attribute_dictionary('SBG')&.keys&.each { |key| document.delete_attribute('SBG', key) }
      raise 'Approved reference must be A2 landscape.' unless (document.page_info.width * 25.4 - 594).abs < 0.1 && (document.page_info.height * 25.4 - 420).abs < 0.1
      document.pages.find { |p| p.name.start_with?('A021 ') }.name = 'A022 - Cut and Fill Plan'
      # Repeat the approved frame when A3 pagination needs another sheet.
      SAMPLES.each do |number, title, _, _|
        next if document.pages.find { |page| page.name.start_with?(number + ' ') }
        page = document.pages.add(number + ' - ' + title)
        copy_sheet_frame(document, page, data[:company])
      end
      keep = SAMPLES.map(&:first)
      document.pages.to_a.each { |p| document.pages.remove(p) unless keep.any? { |id| p.name.start_with?(id + ' ') } }
      manifest = []
      SAMPLES.each do |number, title, key, denominator|
        page = document.pages.find { |p| p.name.start_with?(number + ' ') }
        raise "Reference sheet missing: #{number}" unless page
        # Retain reviewed reusable notes and details; remove the previous project's data.
        page.entities.to_a.each do |entity|
          border = entity.is_a?(Layout::Rectangle) && entity.bounds.height * 25.4 > 390
          x=entity.bounds.upper_left.x*25.4;y=entity.bounds.upper_left.y*25.4
          reusable=(number=='A011' && x>=360 && y<365) || (number=='A013' && x>=350 && y<350) || (number=='A004' && x>=350 && y.between?(60,290)) || number=='A019'
          document.remove_entity(entity) unless border || y>=378 || reusable
        end
        scale_reference_page(page)
        page.name = "#{number} - #{title}"
        views = Array(key)
        sheet_scales = []
        views.each_with_index do |scene_key, index|
          scene = model.pages.find { |p| p.get_attribute(D, 'scene_key') == scene_key }
          bounds = if number == 'A000'
                     box(315,100,240,220)
                   elsif number == 'A020'
                     box(25,35+index*145,370,125)
                   elsif number=='A004'
                     box(25,35,315,290)
                   elsif %w[A011 A012 A013].include?(number)
                     box(155,100,185,225)
                   elsif number == 'A009'
                     box(30, 28 + index * 157, 530, 140)
                   else
                     box(30, 35, 530, 290)
                   end
          viewport = Layout::SketchUpModel.new(model.path, bounds)
          document.add_entity(viewport, document.layers.find { |l| l.name == 'SBG Model Viewports' }, page)
          scene_index = viewport.scenes.index(scene.name)
          raise "Saved model scene missing: #{scene.name}" unless scene_index
          viewport.current_scene = scene_index
          if denominator.positive?
            viewport.perspective = false
            denominator = fitting_scale(viewport, model, scene, denominator, number)
            viewport.scale = 1.0 / denominator
            sheet_scales << denominator
            viewport.set_attribute('SBG', 'printed_scale', denominator)
          end
          viewport.display_background = false
          plan_view = %w[plan_0 plan_1].include?(scene_key)
          viewport.render_mode = plan_view ? Layout::SketchUpModel::HYBRID_RENDER : Layout::SketchUpModel::RASTER_RENDER
          viewport.line_weight = 0.1 if plan_view
          viewport.set_attribute('SBG', 'source_scene_key', scene_key)
          viewport.render
          if %w[plan_0 plan_1].include?(scene_key)
            count=ArchitecturalDimensions.build(document,page,viewport,model,drawing_level_id(model,scene_key))
            page.set_attribute('SBG','generated_dimensions',count)
          end
          if views.length > 1
            x = number == 'A014' ? 22 + index * 186 : 200
            y = number == 'A014' ? 330 : 170 + index * 157
            if %w[A009 A020].include?(number)
              x = ArchitecturalAssets.reference_mm((viewport.bounds.upper_left.x + viewport.bounds.lower_right.x) / 2) - 155
              y = (viewport.get_attribute('SBG', 'drawing_bottom_mm') + 4) / ArchitecturalAssets::PAPER_FACTOR
            end
            label = text(document, page, "#{scene.name.upcase} — 1:#{denominator}", x, y, number == 'A014' ? 178 : 310, 11, true)
            if %w[A009 A020].include?(number)
              style = label.style; style.text_alignment = Layout::Style::ALIGN_CENTER; label.style = style
            end
          end
        end
        denominator = sheet_scales.uniq.length == 1 ? sheet_scales.first : 0 unless sheet_scales.empty?
        page.set_attribute('SBG', 'printed_scale', denominator)
        footer(document, page, data[:project], number, title, denominator)
        captions=[]
        caption_x = 200; caption_y = 345
        if %w[A005 A006 A007 A008 A009 A020].include?(number)
          viewports = page.entities.grep(Layout::SketchUpModel)
          bottom = viewports.map { |view| view.get_attribute('SBG', 'drawing_bottom_mm') }.max
          caption_y = [(bottom + (%w[A009 A020].include?(number) ? 14 : 8)) / ArchitecturalAssets::PAPER_FACTOR, 345].min
          caption_x = ArchitecturalAssets.reference_mm((viewports.first.bounds.upper_left.x + viewports.first.bounds.lower_right.x) / 2) - 155
        end
        captions<<text(document, page, title.upcase, caption_x, caption_y, 310, 16, true) unless number=='A019'
        captions<<text(document, page, denominator.positive? ? "SCALE 1:#{denominator} @ A3" : (%w[A017 A018].include?(number) ? 'OPENING DIAGRAMS 1:100 @ A3' : 'NOT TO SCALE'), caption_x, caption_y + 11, 310, 12)
        if %w[A005 A006 A007 A008 A009 A020].include?(number)
          captions.each { |caption| style = caption.style; style.text_alignment = Layout::Style::ALIGN_CENTER; caption.style = style }
        end
        caption_group=Layout::Group.new(captions)
        caption_group.set_attribute('SBG','site_panel','View caption')
        populate_sheet(document, page, model, number, data[:project]) unless number == 'A000'
        ArchitecturalAnnotations.decorate(document,page,model,number,denominator)
        if %w[A002 A003].include?(number)
          scene = model.pages.find { |item| item.get_attribute(D, 'scene_key') == key }
          viewport = page.entities.grep(Layout::SketchUpModel).first
          ArchitecturalSearchableLabels.build(document,page,viewport,model,scene)
        end
        manifest << { sheet: number, scene_key: key, scene_name: views.map { |k| model.pages.find { |p| p.get_attribute(D, 'scene_key') == k }.name }, scale: denominator }
      end
      SAMPLES.each_with_index do |spec,index|
        page=document.pages.find{|p|p.name.start_with?(spec.first+' ')}
        document.pages.reorder(page,index)
      end
      populate_sheet(document, document.pages.first, model, 'A000', data[:project])
      document.page_info.width = 420.0 / 25.4
      document.page_info.height = 297.0 / 25.4
      document.units = Layout::Document::DECIMAL_MILLIMETERS
      document.set_attribute('SBG', 'paper_size', 'A3')
      document.set_attribute('SBG', 'generator_phase', 'full_draft')
      document.set_attribute('SBG', 'generator_source', model.path)
      document.set_attribute('SBG', 'source_model_sha256', data[:model_sha256])
      document.set_attribute('SBG', 'appearance_reference_sha256', data[:reference_sha256])
      document.set_attribute('SBG', 'status', 'Full sheet draft; annotations and technical content require review')
      raise 'Model or reference changed during export.' unless Digest::SHA256.file(model.path).hexdigest == data[:model_sha256] && Digest::SHA256.file(REFERENCE).hexdigest == data[:reference_sha256] && !model.modified?
      staging = File.join(Dir.tmpdir, 'sbg-drawing-' + Process.pid.to_s + '-' + Time.now.strftime('%Y%m%d%H%M%S%L') + '.layout')
      document.save(staging)
      reread = Layout::Document.open(staging)
      raise 'Saved draft sheet count differs.' unless reread.pages.length == SAMPLES.length
      raise 'Old project identity survived.' if reread.pages.any? { |p| p.entities.grep(Layout::FormattedText).any? { |t| old_project_identity?(t.plain_text, data[:project]) } }
      checks=verify_saved(reread,model)
      if File.exist?(output)
        backup = output.sub(/\.layout\z/i, '') + '.before-replacement-' + Time.now.strftime('%Y%m%d-%H%M%S-%L') + '.layout'
        FileUtils.cp(output, backup)
        raise 'Recovery copy verification failed.' unless Digest::SHA256.file(output).hexdigest == Digest::SHA256.file(backup).hexdigest
      end
      FileUtils.cp(staging, output)
      raise 'Saved drawing verification failed.' unless Digest::SHA256.file(staging).hexdigest == Digest::SHA256.file(output).hexdigest
      { output: output, sheets: manifest, checks:checks, status: 'Full sheet draft', model_unchanged: true }
    end

    def verify_saved(document,model)
      raise 'Saved paper must be A3 landscape.' unless (document.page_info.width * 25.4 - 420).abs < 0.1 && (document.page_info.height * 25.4 - 297).abs < 0.1
      raise 'Saved drawing units must be millimetres.' unless document.units == Layout::Document::DECIMAL_MILLIMETERS
      actual=document.pages.to_a.map{|p|p.name.split.first}
      raise 'Saved sheet register/order differs.' unless actual==SAMPLES.map(&:first)
      report=[]
      SAMPLES.each do |number,title,keys,denominator|
        page=document.pages.find{|p|p.name.start_with?(number+' ')}
        views=page.entities.grep(Layout::SketchUpModel)
        raise "Viewport count differs on #{number}." unless views.length==Array(keys).length
        raise "Saved scene keys differ on #{number}." unless views.map { |view| view.get_attribute('SBG', 'source_scene_key') } == Array(keys)
        texts = []
        collect = lambda do |entities|
          entities.each do |entity|
            texts << entity.plain_text if entity.is_a?(Layout::FormattedText)
            collect.call(entity.entities) if entity.is_a?(Layout::Group)
          end
        end
        collect.call(page.entities)
        page.entities.each do |entity|
          bounds = entity.bounds
          tolerance = 0.1 / 25.4
          unless bounds.upper_left.x >= -tolerance && bounds.upper_left.y >= -tolerance &&
                 bounds.lower_right.x <= document.page_info.width + tolerance && bounds.lower_right.y <= document.page_info.height + tolerance
            raise "Drawing content extends off A3 on #{number}."
          end
        end
        raise "An A2 paper label survived on #{number}." if texts.any? { |text| text.match?(/\bA2\b/) }
        printed = page.get_attribute('SBG', 'printed_scale', 0)
        raise "Paper/scale caption differs on #{number}." unless texts.any? { |text| text.include?(printed.positive? ? "SCALE 1:#{printed} @ A3" : (%w[A017 A018].include?(number) ? 'OPENING DIAGRAMS 1:100 @ A3' : 'NOT TO SCALE')) }
        if %w[A005 A006 A007 A008].include?(number)
          title_text = page.entities.grep(Layout::FormattedText).find { |text| text.plain_text == title.upcase && text.group && text.group.get_attribute('SBG', 'site_panel') == 'View caption' }
          bottom = views.map { |view| view.get_attribute('SBG', 'drawing_bottom_mm') }.max
          gap = title_text.bounds.upper_left.y * 25.4 - bottom
          raise "Elevation caption is not beside its drawing on #{number}." unless gap.between?(7.9,8.1)
        end
        views.each do |v|
          actual_scale = v.get_attribute('SBG', 'printed_scale', 0)
          raise "Actual viewport scale differs on #{number}." if denominator.positive? && !([100, 200].include?(actual_scale) && (v.scale-1.0/actual_scale).abs<0.000001 && !v.perspective?)
          raise "Sheet and viewport scale differ on #{number}." if printed.positive? && printed != actual_scale
          raise "Drawing frame extends off A3 on #{number}." unless v.bounds.upper_left.x >= 0 && v.bounds.upper_left.y >= 0 && v.bounds.lower_right.x <= document.page_info.width && v.bounds.lower_right.y <= document.page_info.height
        end
        dimensions=page.entities.grep(Layout::LinearDimension)
        if %w[A002 A003].include?(number)
          raise "Floor dimensions missing on #{number}." if dimensions.empty?
          dimensions.each do |dim|
            style=dim.style
            raise 'Approved dimension font changed.' unless style.font_family=='Arial Narrow' && (style.font_size-5).abs<0.01
          end
        end
        if %w[A017 A018].include?(number)
          field=number=='A017' ? 'window_spec_json' : 'door_spec_json'
          raise "Opening schedule omits records on #{number}." unless page.get_attribute('SBG','schedule_records').to_i==records(model,field).length
        end
        raise "Sheet frame missing on #{number}." unless page.entities.grep(Layout::Rectangle).any?{|e|e.bounds.height*25.4>270}
        report<<{sheet:number,viewports:views.length,dimensions:dimensions.length}
      end
      report
    end

    def company_logo_path(company)
      data = company['logo_data'].to_s
      if data.empty?
        source = company['logo_source'].to_s
        return nil unless File.file?(source) && %w[.png .jpg .jpeg].include?(File.extname(source).downcase)
        raise 'The company logo must be under 2 MB.' if File.size(source) > 2_000_000
        bytes = File.binread(source)
        type = File.extname(source).downcase == '.png' ? 'png' : 'jpeg'
      else
        raise 'The company logo must be under 2 MB.' if data.bytesize > 2_666_736
        match = /\Adata:image\/(png|jpeg);base64,([A-Za-z0-9+\/=]+)\z/.match(data)
        raise 'Choose a valid PNG or JPEG company logo.' unless match
        type = match[1]
        bytes = Base64.strict_decode64(match[2])
      end
      raise 'The company logo must be under 2 MB.' if bytes.empty? || bytes.bytesize > 2_000_000
      signature = type == 'png' ? "\x89PNG\r\n\x1a\n".b : "\xff\xd8\xff".b
      raise 'Choose a valid PNG or JPEG company logo.' unless bytes.start_with?(signature)
      return source if data.empty?
      path = File.join(Dir.tmpdir, "sbg-owner-logo-#{Digest::SHA256.hexdigest(bytes)}.#{type == 'jpeg' ? 'jpg' : 'png'}")
      raise 'The temporary logo path is linked.' if File.symlink?(path)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.binmode; file.write(bytes) } unless File.exist?(path)
      raise 'The saved company logo could not be verified.' unless Digest::SHA256.file(path).hexdigest == Digest::SHA256.hexdigest(bytes)
      path
    end

    def copy_sheet_frame(document,page,company = {})
      source=document.pages.find{|p|p.name.start_with?('A001 ')}
      layer=document.layers.find{|l|l.name=='SBG Sheet Information'}
      source.entities.each do |e|
        next unless e.bounds.upper_left.y*25.4>=378 || (e.is_a?(Layout::Rectangle) && e.bounds.height*25.4>270)
        c=case e
          when Layout::FormattedText
            t=Layout::FormattedText.new(e.plain_text,e.bounds);t.rtf=e.rtf;t
          when Layout::Rectangle
            r=Layout::Rectangle.new(e.bounds);r.type=e.type;r.radius=e.radius if e.radius.is_a?(Numeric);r
          when Layout::Path
            points=e.points;t=Layout::Path.new(points[0],points[1]);points.drop(2).each{|point|t.append_point(point)};t
          when Layout::Image
            logo=company_logo_path(company)
            next unless logo
            Layout::Image.new(File.expand_path(logo),e.bounds)
          end
        next unless c
        c.style=e.style unless c.is_a?(Layout::Image)
        document.add_entity(c,layer,page)
      end
    end

    def rows(document, page, entries, x = 25, y = 40, width = 540)
      entries.each_with_index { |entry, i| text(document, page, entry.to_s, x, y + i * 7, width, 10) }
    end

    def records(model, field)
      model.entities.filter_map do |entity|
        raw = entity.get_attribute(D, field) if entity.respond_to?(:get_attribute)
        next unless raw
        [entity, JSON.parse(raw)]
      end
    end

    def populate_sheet(document, page, model, number, project)
      case number
      when 'A000'
        text(document,page,'SOLID BUILDING GROUP',25,27,540,22,true)
        text(document,page,project['project_name'].upcase,25,48,540,18,true)
        text(document,page,[project['job_address'],project['suburb'],project['state'],project['postcode']].compact.join(', '),25,64,540,11)
        text(document,page,'CLIENT: '+project['client'].to_s,25,76,540,10)
        text(document,page,'ARCHITECTURAL DRAWING REGISTER',25,99,540,14,true)
        entries = SAMPLES.map do |id, title, _, _|
          sheet = document.pages.find { |candidate| candidate.name.start_with?(id + ' ') }
          scale = sheet.get_attribute('SBG', 'printed_scale', 0)
          [id + '  ' + title, scale.positive? ? '1:' + scale.to_s : 'As shown']
        end
        ArchitecturalAnnotations.table(document,page,'DRAWING / TITLE / PRINTED SCALE',entries,25,111,275)
      when 'A017', 'A018'
        ArchitecturalSchedules.build(document,page,model,number=='A017')
      when 'A019'
        datum=JSON.parse(model.get_attribute(D,'project_datum_json','{}'))['model_z_zero_rl_m']
        levels=JSON.parse(model.get_attribute(D,'trace_setup_json','{}'))['levels'] || []
        page.entities.grep(Layout::FormattedText).each do |e|
          next unless ArchitecturalAssets.reference_mm(e.bounds.upper_left.y).between?(227,230)
          style=e.style
          e.plain_text=levels.map{|l| "#{l['name']}: RL #{format('%.3f',datum.to_f+l['rl_mm'].to_f/1000)}"}.join('; ')
          e.style=style
        end
      end
      text(document, page, 'DRAFT — model views generated; project technical information and drawing placement require review.', 18, 368, 555, 8)
    end

    def old_project_identity?(text, project)
      remaining = text.dup
      %w[project_name job_address suburb client reference].map { |key| project[key].to_s.strip }
        .reject(&:empty?).sort_by { |value| -value.length }.each do |value|
          remaining.gsub!(/#{Regexp.escape(value)}/i, '')
        end
      remaining.match?(/Cordeaux|Rock Salt|DA0842/i)
    end

    def drawing_level_id(model, scene_key)
      index = Integer(scene_key.sub('plan_', ''))
      levels = JSON.parse(model.get_attribute(D, 'trace_setup_json', '{}')).fetch('levels', [])
      levels = levels.sort_by { |level| level['rl_mm'].to_f }
      return levels[index].fetch('id') if levels[index]
      index.zero? ? 'ground-level' : "level-#{index}"
    end

    def default_drawing_filename(model)
      job = JSON.parse(model.get_attribute(D, 'job_info_json', '{}'))
      name = job.dig('project', 'project_name').to_s.strip
      name = File.basename(model.path, File.extname(model.path)) if name.empty?
      raise 'Project identity is missing; complete Project Settings first.' if name.empty?
      name = name.gsub(/[<>:"\/\\|?*\x00-\x1f]/, '-').sub(/[. ]+\z/, '')
      name + '.layout'
    end

    def start
      model_path = Sketchup.active_model.path.to_s
      default_folder = model_path.empty? ? Dir.home : File.dirname(model_path)
      folder = Sketchup.read_default('SBG Architectural Drawings', 'output_folder', default_folder)
      folder = default_folder unless File.directory?(folder)
      output = UI.savepanel('Save architectural drawings', folder, default_drawing_filename(Sketchup.active_model))
      return unless output
      output += '.layout' unless output.downcase.end_with?('.layout')
      replace = File.exist?(output)
      if replace
        answer = UI.messagebox('Replace this drawing with a regenerated draft? A verified recovery copy will retain the previous drawing, including manual edits.', MB_YESNO)
        return unless answer == IDYES
      end
      result = sample(Sketchup.active_model, output, replace: replace)
      Sketchup.write_default('SBG Architectural Drawings', 'output_folder', File.dirname(output))
      url = 'file:///' + URI::DEFAULT_PARSER.escape(File.expand_path(output).tr('\\', '/'))
      raise 'The draft was saved, but LayOut could not be launched. Open the saved drawing directly.' unless UI.openURL(url)
      Sketchup.set_status_text('Full architectural draft opened in LayOut for review.')
      result
    rescue StandardError => error
      UI.messagebox(error.message)
    end

    def command
      @command ||= UI::Command.new('Architectural Drawings - draft generator') { start }.tap do |cmd|
        cmd.small_icon = cmd.large_icon = File.join(__dir__, 'icons', 'architectural_drawings.png')
        cmd.tooltip = 'SBG Architectural Drawings - test prototype'
        cmd.status_bar_text = 'Generate the complete linked draft drawing set in LayOut.'
      end
    end

    def install(toolbar)
      toolbar.add_item(command)
    end
  end
end
