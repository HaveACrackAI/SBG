# frozen_string_literal: true
require 'json'
require 'open3'
require 'fileutils'
require 'digest'
require 'uri'
require 'tempfile'
require 'base64'
require_relative 'drawing_packet'
require_relative 'library_adapter'

module SolidBuildingGroupBuild
  # Catalogue editing is independent of the active model and its save callbacks.
  module ProjectLibrary
    extend self
    def store_root
      root = ENV['SBG_LIBRARY_STORE_ROOT'].to_s
      root = File.expand_path('../../SB Library/Personal', __dir__) if root.empty?
      expanded = File.expand_path(root)
      raise 'The library store cannot be inside Dropbox.' if expanded.tr('\\','/').match?(%r{(?:^|/)Dropbox(?:/|$)}i)
      expanded
    end

    def request(command, data = {})
      FileUtils.mkdir_p(store_root)
      python = DrawingPacket.send(:find_python)
      raise 'The SBG Python runtime is unavailable.' unless python
      response = nil
      Tempfile.create(['sbg-library-response', '.json']) do |result|
        result.close
        _out, _err, status = Open3.capture3(python, '-X', 'utf8', File.join(__dir__, 'backend', 'library_store.py'), '--response-file', result.path,
          stdin_data: data.merge('command'=>command,'db_path'=>File.join(store_root,'library.sqlite3')).to_json)
        response = JSON.parse(File.read(result.path))
        raise response['error'].to_s unless status.success? && response['ok']
      end
      if %w[save_material delete_material].include?(command)
        @personal_cache=nil
        @removed_material_ids=nil
      end
      response['result']
    rescue JSON::ParserError
      raise 'The library database returned an invalid response.'
    end

    def copy_image(source)
      raise 'Choose a PNG or JPEG image.' unless File.file?(source) && %w[.png .jpg .jpeg].include?(File.extname(source).downcase)
      raise 'The image must be smaller than 20 MB.' if File.size(source)>20*1024*1024
      signature=File.binread(source, 8)
      raise 'The file is not a PNG or JPEG image.' unless signature.start_with?("\x89PNG\r\n\x1a\n".b) || signature.start_with?("\xff\xd8\xff".b)
      relative='images/'+Digest::SHA256.file(source).hexdigest+File.extname(source).downcase
      target=File.join(store_root,relative)
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(source,target) unless File.file?(target)
      relative
    end

    def seed
      rows=LibraryAdapter.texture_materials.reject { |row| row['origin']=='personal' }.map do |original|
        row=Marshal.load(Marshal.dump(original))
        source=LibraryAdapter.texture_path(original)
        if source && File.file?(source)
          row['image_path']=copy_image(source)
        end
        # The imported data remains intact; only absolute display image locations
        # are replaced by a local library asset reference for database portability.
        row.delete('display_texture_path')
        row['texture_path']=row['image_path'] if row['texture_path'].to_s.match?(%r{\A(?:[A-Za-z]:|/)})
        row
      end
      [
        ['sbg.material.plasterboard.standard','Gyprock 10mm Standard',10],
        ['sbg.material.plasterboard.aquachek','Gyprock Aquachek 10mm',10],
        ['sbg.material.villaboard.wet','Villaboard Wet Area',nil],
        ['sbg.material.plasterboard.firecheck','Gyprock Firecheck 13mm',13]
      ].each do |id,name,thickness|
        row={'id'=>id,'name'=>name,'brand'=>'Generic','category'=>'Internal Finishes','sbg_targets'=>['wall.internal.lining'],'source'=>'Existing SBG internal-lining choices'}
        row['thickness_mm']=thickness if thickness
        rows << row
      end
      rows << {'id'=>'sbg.profile.skirting.square_edge','name'=>'Square-edge skirting','brand'=>'Generic','category'=>'Skirting profiles','sbg_targets'=>['wall.skirting'],'profile_geometry'=>'rectangle','scalable'=>true,'notes'=>'Generic square-edge profile. Choose height and thickness in the wall editor.'}
      request('import_catalogue','materials'=>rows)
    end

    def material_records
      rows=request('list')
      rows = rows.reject { |row|row['category']=='Hardware' && row['asset_kind']=='hardware_reference' } if defined?(DoorHardware)
      rows + us_starter_records
    end

    def us_starter_records
      LibraryAdapter.us_materials.filter_map do |record|
        next unless LibraryAdapter.us_catalogue_visible?(record)
        LibraryAdapter.map_catalogue_record(record).merge('origin'=>'imported')
      end
    end

    def browse_records(us: LibraryAdapter.us_residential?)
      if us
        hardware = material_records.select do |row|
          row['category'] == 'Hardware' && row['asset_kind'] == 'door_hardware_component' &&
            !row['id'].to_s.start_with?('us.') && !us_personal_material?(row)
        end
        return us_starter_records.reject { |row| row['category'] == 'Hardware' } +
          hardware + us_rendering_records.reject { |row| row['deleted'] } +
          personal_materials.select { |row| us_personal_material?(row) }
      end
      rows = material_records.reject { |row| row['id'].to_s.start_with?('us.') || us_personal_material?(row) }
      rows += LibraryAdapter.australian_construction_materials(rows)
      if defined?(SteelSections)
        ids = rows.map { |row| row['id'] }
        rows += SteelSections.australian_starter_records.reject { |row| ids.include?(row['id']) }
      end
      rows
    end

    def us_personal_material?(record)
      record['origin']=='personal' && record['country']=='US' && record['dimension_units']=='in'
    end

    def personal_materials
      request('list', 'origin'=>'personal')
    end

    def us_rendering_records
      source_rows = personal_material_records_for_adapter
      {
        'smooth-stucco' => ['au.fresh.9fde62705fd615316888b391', 'Smooth Stucco'],
        'textured-stucco' => ['au.fresh.f59bc011e4346c4869b20877', 'Textured Stucco'],
        'mortar-wash' => ['au.fresh.802c9d89ab73c8a7afe710f7', 'Mortar Wash (Bagged Brick)']
      }.filter_map do |key, (source_id, name)|
        source = source_rows.find { |row| row['id'] == source_id && row['category'] == 'Rendering' }
        next unless source

        record = source.merge('id'=>"us.rendering.#{key}", 'name'=>name, 'country'=>'US',
                              'origin'=>'imported', 'currency'=>'USD', 'cost'=>nil,
                              'sbg_targets'=>['wall.render'])
        %w[texture_width texture_height].each do |field|
          match = record[field].to_s.match(/\A([0-9.]+)mm\z/)
          record[field] = "#{match[1].to_f / 25.4}in" if match
        end
        record
      end
    end

    def removed_material_ids
      return [] unless File.file?(File.join(store_root,'library.sqlite3'))
      @removed_material_ids ||= request('list','read_only'=>true,'include_deleted'=>true).select{|row|row['deleted']}.map{|row|row['id']}
    end

    # Reading the adapter never creates a database or imports source assets.
    def personal_material_records_for_adapter
      database=File.join(store_root,'library.sqlite3')
      return [] unless File.file?(database)
      stamp=[database,File.mtime(database).to_f,File.size(database)]
      return @personal_cache[1] if @personal_cache && @personal_cache[0]==stamp
      records=request('list','read_only'=>true,'include_deleted'=>true).select{|row|row['origin']=='personal'||(row['country']=='AU' && row['subgroup'].to_s.downcase.include?('decking') && Array(row['sbg_targets']).include?('floor.sheeting'))||%w[sbg.material.plasterboard.standard sbg.material.plasterboard.aquachek sbg.material.villaboard.wet sbg.material.plasterboard.firecheck].include?(row['id'])}.map do |row|
        item=Marshal.load(Marshal.dump(row))
        image=item['image_path']
        if image && !image.empty?
          resolved=File.expand_path(image,store_root)
          raise 'A personal material image points outside its library.' unless resolved.start_with?(store_root+File::SEPARATOR)
          item['display_texture_path']=resolved if File.file?(resolved)
        end
        item
      end
      @personal_cache=[stamp,records]
      records
    end

    def dialog
      @dialog
    end

    def save_profile_outline(record)
      return unless record.key?('profile_points')

      raw = record.delete('profile_points')
      units = record.fetch('dimension_units')
      scale = {'in'=>25.4, 'mm'=>1.0}.fetch(units)
      unless raw.is_a?(Array) && raw.length.between?(3, 400) && raw.all? { |pair| pair.is_a?(Array) && pair.length==2 && pair.all? { |value| value.is_a?(Numeric) && value.finite? && value >= 0 } }
        raise ArgumentError, 'Enter at least three nonnegative depth and height pairs for the trim profile.'
      end
      outline = FloorOutline.validate(raw.map { |pair| pair.map { |value| value*scale } })
      xs, ys = outline.transpose
      depth, height = xs.max-xs.min, ys.max-ys.min
      record.merge!('asset_kind'=>'profile_geometry', 'profile_outline_mm'=>outline,
                    'profile_width_mm'=>depth, 'profile_height_mm'=>height,
                    'width'=>depth/scale, 'height'=>height/scale, 'thickness'=>depth/scale)
    end

    def us_profile_preview(row)
      points = row['profile_outline_mm']
      return unless points.is_a?(Array) && points.length >= 3

      xs, ys = points.transpose.map { |axis| axis.map(&:to_f) }
      width = xs.max - xs.min
      height = ys.max - ys.min
      return unless width.positive? && height.positive?

      padding = [width, height].max * 0.1
      view_box = [xs.min - padding, ys.min - padding, width + 2 * padding, height + 2 * padding].join(' ')
      polygon = xs.zip(ys).map { |point| point.join(',') }.join(' ')
      svg = %(<svg xmlns="http://www.w3.org/2000/svg" viewBox="#{view_box}"><title>Profile cross-section</title><polygon points="#{polygon}" fill="#287083"/></svg>)
      'data:image/svg+xml,' + URI.encode_www_form_component(svg).gsub('+', '%20')
    end

    def decking_preview(row,file)
      return unless row['country']=='AU' && row['subgroup'].to_s.downcase.include?('decking') && Array(row['sbg_targets']).include?('floor.sheeting')
      return unless file && File.file?(file) && %w[.jpg .jpeg .png].include?(File.extname(file).downcase)
      mime=File.extname(file).downcase=='.png' ? 'image/png' : 'image/jpeg'
      image=Base64.strict_encode64(File.binread(file))
      width=row['width'] || 90
      gaps=(1..4).map{|i|%(<rect y="#{i*25}" width="240" height="#{25*5.0/(width.to_f+5)}" fill="#e5e9eb"/>)}.join
      svg=%(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 150"><rect width="240" height="150" fill="#f4f7f8"/><image href="data:#{mime};base64,#{image}" width="240" height="125" preserveAspectRatio="xMidYMid slice"/>#{gaps}<text x="120" y="142" text-anchor="middle" font-family="sans-serif" font-size="11" fill="#153540">Starting width #{width} mm · 5 mm gap</text></svg>)
      'data:image/svg+xml;base64,'+Base64.strict_encode64(svg)
    end

    def post_preview(row, file)
      return unless row['category']=='Engineering Timber'
      dimensions=LibraryAdapter.section_dimensions(row)
      dimensions=[row['diameter_mm'],row['diameter_mm']] if row['section_shape']=='round' && row['diameter_mm']
      width,depth=dimensions || [1.0,1.0]
      return unless [width,depth].all?{|size|size.finite? && size>0}
      drawn_width,drawn_depth=[width,depth].map{|size|72*size/[width,depth].max}
      rgb=row['material_rgb'] || row['tint_rgb'] || [181,142,92]
      fill='#'+rgb.map{|value|'%02x'%value.to_i.clamp(0,255)}.join
      texture=''
      if file && File.file?(file) && %w[.jpg .jpeg .png].include?(File.extname(file).downcase)
        mime=File.extname(file).downcase=='.png' ? 'image/png' : 'image/jpeg'
        texture=%(<image href="data:#{mime};base64,#{Base64.strict_encode64(File.binread(file))}" width="72" height="72" preserveAspectRatio="xMidYMid slice"/> )
        fill='url(#wood)'
      end
      imperial=row['country']=='US'
      label=if dimensions
        sizes=dimensions.map{|size|format('%g',(size/(imperial ? 25.4 : 1)).round(4))}
        "#{sizes[1]} × #{sizes[0]} #{imperial ? 'in' : 'mm'}"
      else
        'Custom section size'
      end
      shape=if row['name'].to_s.match?(/\bround\b/i)
        %(<circle cx="165" cy="53" r="36" fill="#{fill}" stroke="#51606a"/>)
      else
        %(<rect x="#{165-drawn_width/2}" y="#{53-drawn_depth/2}" width="#{drawn_width}" height="#{drawn_depth}" fill="#{fill}" stroke="#51606a"/>)
      end
      svg=%(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 140"><defs><pattern id="wood" width="72" height="72" patternUnits="userSpaceOnUse">#{texture}</pattern></defs><rect width="240" height="140" fill="#f4f7f8"/><rect x="23" y="17" width="60" height="72" fill="#{fill}" stroke="#51606a"/>#{shape}<g font-family="sans-serif" text-anchor="middle" fill="#153540"><text x="53" y="106" font-size="11">Finish</text><text x="165" y="106" font-size="11">Section</text><text x="120" y="127" font-size="13">#{label}</text></g></svg>)
      'data:image/svg+xml;base64,'+Base64.strict_encode64(svg)
    end

    def us_section_size_preview(row)
      section = row['section_size_preview_mm']
      return unless section.is_a?(Hash)

      width, depth = section.values_at('width_mm', 'depth_mm')
      return unless [width, depth].all? { |size| size.is_a?(Numeric) && size.finite? && size.positive? }

      largest = [width, depth].max
      drawn_width, drawn_depth = [width, depth].map { |size| 92 * (size / largest.to_f) }
      inches = [width, depth].map { |size| format('%g', (size / 25.4).round(4)) }
      label = "#{inches[0]} × #{inches[1]} in"
      svg = <<~SVG
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 164">
          <rect width="240" height="164" fill="#f4f7f8"/>
          <rect x="#{120-drawn_width/2}" y="#{52-drawn_depth/2}" width="#{drawn_width}" height="#{drawn_depth}" fill="#d0e2e8" stroke="#287083"/>
          <g text-anchor="middle" font-family="sans-serif" fill="#153540">
            <text x="120" y="115" font-size="16">#{label}</text>
            <text x="120" y="133" font-size="11">Technical diagram — width × depth</text>
            <text x="120" y="149" font-size="10">Eased edges and radii omitted</text>
          </g>
        </svg>
      SVG
      'data:image/svg+xml,' + URI.encode_www_form_component(svg).gsub('+', '%20')
    end

    def us_product_size_preview(row)
      envelope = row['product_size_preview_mm']
      return unless envelope.is_a?(Hash) && envelope['kind'] == 'flat_dimensional_envelope'

      dimensions = envelope.values_at('width_mm', 'length_mm', 'thickness_mm')
      return unless dimensions.all? { |size| size.is_a?(Numeric) && size.finite? && size.positive? }
      return unless envelope['caption'].is_a?(String) && !envelope['caption'].strip.empty?

      width, length, thickness = dimensions.map { |size| format('%g', (size / 25.4).round(4)) }
      svg = <<~SVG
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 164">
          <rect width="240" height="164" fill="#f4f7f8"/>
          <path d="M54 24h130v55H54z M54 79l10 8h130l-10-8 M184 24l10 8v55" fill="#d0e2e8" stroke="#287083"/>
          <g text-anchor="middle" font-family="sans-serif" fill="#153540">
            <text x="120" y="106" font-size="13">Width #{width} in · Length #{length} in</text>
            <text x="120" y="124" font-size="13">Thickness #{thickness} in</text>
            <text x="120" y="147" font-size="11">Dimensional envelope — not to scale</text>
          </g>
        </svg>
      SVG
      'data:image/svg+xml,' + URI.encode_www_form_component(svg).gsub('+', '%20')
    end

    def us_masonry_preview(row)
      rgb=Array(row['tint_rgb'])
      return unless %w[Masonry Solid\ Walls].include?(row['category']) &&
                    rgb.size==3 && rgb.all? { |channel| channel.is_a?(Integer) && channel.between?(0,255) }

      ratio=Float(row.fetch('unit_length_mm'))/Float(row.fetch('unit_height_mm'))
      width=120
      height=(width/ratio).round
      fill='#'+rgb.map { |channel| '%02x' % channel }.join
      svg=%(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 360 180" role="img"><title>Illustrative masonry swatch</title><defs><pattern id="bond" width="#{width}" height="#{height*2}" patternUnits="userSpaceOnUse"><rect width="#{width}" height="#{height*2}" fill="#{fill}"/><path d="M0 0H#{width}M0 #{height}H#{width}M0 0V#{height}M#{width/2} #{height}V#{height*2}" stroke="#ded5c6" stroke-width="3"/></pattern></defs><rect width="360" height="180" fill="url(#bond)"/></svg>)
      'data:image/svg+xml,'+URI.encode_www_form_component(svg).gsub('+','%20')
    end

    def us_insulation_banner(row)
      return unless row['country'] == 'US' && row['category'] == 'Insulation'

      label, color = {
        'Wall batts' => ['WALL BATTS', '#405878'],
        'Ceiling and floor batts' => ['CEILING / FLOOR BATTS', '#6b4a70'],
        'Blown-in attic insulation' => ['BLOWN-IN ATTIC INSULATION', '#6b4a70'],
        'Metal roof blankets' => ['METAL ROOF BLANKET', '#345a59'],
        'Roof underlayment' => ['ROOF UNDERLAYMENT', '#4a525b'],
        'Wall housewrap' => ['WALL HOUSEWRAP', '#4a525b']
      }.fetch(row['subgroup'], [])
      return unless label

      rating = row['r_value_us'].to_f
      title = rating.finite? && rating.positive? ? "R-#{format('%g', rating)}" : label
      subtitle = title == label ? 'WEATHER PROTECTION' : label
      size = title == label ? 19 : 44
      svg = %(<svg xmlns="http://www.w3.org/2000/svg" width="360" height="150" viewBox="0 0 360 150"><rect width="360" height="150" fill="#{color}"/><g fill="white" text-anchor="middle" font-family="sans-serif"><text x="180" y="78" font-size="#{size}" font-weight="bold">#{title}</text><text x="180" y="109" font-size="13">#{subtitle}</text></g></svg>)
      'data:image/svg+xml;base64,' + Base64.strict_encode64(svg)
    end

    def ui_records(selectable: false, us: LibraryAdapter.us_residential?)
      rows = browse_records(us: us)
      rows = rows.reject { |row| row['reference_only'] == true } if selectable
      rows.map do |row|
        if row['origin'] == 'imported' && (row['country'] == 'US' || (us && row['asset_kind'] == 'door_hardware_component'))
          dimensions = {
            'length' => row['unit_length_mm'] || row['panel_length_mm'] || row['board_length_mm'] || row['length'],
            'width' => row['unit_width_mm'] || row['panel_width_mm'] || row['board_width_mm'] || row['section_width_mm'] || row['unit_depth_mm'] || row['width'],
            'height' => row['unit_height_mm'] || row['section_depth_mm'] || row['height'],
            'thickness' => row['thickness_mm'] || row['thickness']
          }
          row = row.merge(dimensions.compact.transform_values { |mm| (mm.to_f / 25.4).round(5) }, 'dimension_units' => 'in')
        end
        image=row['profile_preview_path'] || row['surface_preview_path'] || row['image_path']
        packaged = LibraryAdapter.us_asset_file(row, preview: true) || LibraryAdapter.us_asset_file(row) ||
          (!us && LibraryAdapter.australian_construction_asset(row))
        file = packaged || (image && File.expand_path(image,store_root))
        file=nil if file && !packaged && !file.start_with?(store_root+File::SEPARATOR)
        if row['category']=='Steel' && defined?(SteelSections) && (steel_preview=SteelSections.preview(row))
          row.reject { |key, _| key=='manufacturer_preview_url' }.merge(
            'preview_image'=>steel_preview,'preview_label'=>'Schematic steel cross-section')
        elsif (preview=us_insulation_banner(row))
          row.merge('preview_image'=>preview)
        elsif (preview=decking_preview(row,file))
          row.merge('preview_image'=>preview,'preview_label'=>'Deck boards with existing finish; editable starting dimensions')
        elsif (preview=post_preview(row,file))
          row.merge('preview_image'=>preview,'preview_label'=>'Post finish and section')
        elsif file && (packaged || file.start_with?(store_root+File::SEPARATOR)) && File.file?(file)
          row = row.reject { |key, _| key == 'manufacturer_preview_url' } if packaged
          row.merge('preview_image'=>'file:///'+URI::DEFAULT_PARSER.escape(file.tr('\\','/')))
        elsif row['country']=='US' && (section_preview=us_section_size_preview(row))
          row.merge('preview_image'=>section_preview,'preview_label'=>'Technical diagram: section width and depth')
        elsif row['country']=='US' && (product_preview=us_product_size_preview(row))
          row.merge('preview_image'=>product_preview,'preview_label'=>'Technical diagram: dimensional envelope',
                    'preview_caption'=>row.fetch('product_size_preview_mm').fetch('caption'))
        elsif (preview=us_profile_preview(row)) || (row['country']=='US' && (preview=us_masonry_preview(row)))
          row.merge('preview_image'=>preview)
        else
          row
        end
      end
    end

    def javascript(value)
      value.to_json.gsub('<', '\\u003c').gsub('>', '\\u003e').gsub('&', '\\u0026')
    end

    def choose(target:, category: nil, &selection_callback)
      records = browse_records
      category ||= records.find{|record|Array(record['sbg_targets']).include?(target)}&.fetch('category',nil)
      category = records.map{|record|record['category']}.find{|name|LibraryAdapter.category_aliases(category).include?(name)} || category
      insulation_targets = %w[wall.insulation floor.insulation ceiling.insulation roof.insulation roof.membrane wall.membrane]
      picker_target = target if LibraryAdapter.us_residential? && insulation_targets.include?(target)
      show(target:picker_target, category:category, &selection_callback)
    end

    def show(target: nil, category: nil, record_ids: nil, &selection_callback)
      @dialog&.close
      dialog=UI::HtmlDialog.new(dialog_title:'SBG Project Library',preferences_key:'SBGProjectLibrary',width:980,height:780,resizable:true,scrollable:true,style:UI::HtmlDialog::STYLE_DIALOG)
      @dialog=dialog
      dialog.set_file(File.join(__dir__,'ui','project_library.html'))
      attach(dialog, target:target, category:category, record_ids:record_ids, &selection_callback)
      dialog.show
    end

    def execute_library(dialog, embedded, script)
      script = "(()=>{const window=document.getElementById('projectLibraryFrame').contentWindow;#{script}})()" if embedded
      dialog.execute_script(script)
    end

    def attach(dialog, target: nil, category: nil, embedded: false, record_ids: nil, &selection_callback)
      picker = !selection_callback.nil?
      draft_system=nil
      regional_us=-> {draft_system ? draft_system=='imperial' : LibraryAdapter.us_residential?}
      picker_rows = lambda do
        rows = ui_records(selectable:picker,us:regional_us.call)
        record_ids ? rows.select { |row| record_ids.include?(row['id']) } : rows
      end
      if embedded
        dialog.add_action_callback('previewLibraryRegion') do |_context,system|
          begin
            raise 'Choose Metric or Imperial.' unless %w[metric imperial].include?(system)
            saved=Sketchup.active_model.get_attribute(JobInfo::D,'job_info_json')
            if saved && JobInfo.data(Sketchup.active_model).dig('project','measurement_system')!=system
              raise 'This project retains its saved regional setup.'
            end
            draft_system=system
            execute_library(dialog,embedded,"window.setLibraryRegion(#{javascript(regional_us.call ? 'US Residential · Imperial' : 'Australian catalogue')});window.receiveLibrary(#{javascript(ui_records(us:regional_us.call))})")
          rescue StandardError=>error
            execute_library(dialog,embedded,"window.libraryError(#{javascript(error.message)})")
          end
        end
      end
      dialog.add_action_callback('deleteLibraryMaterial') do |_context,identity|
        begin
          row=browse_records(us:regional_us.call).find{|item|item['id']==identity}
          raise 'Choose a valid material.' unless row && (!record_ids || record_ids.include?(identity))
          raise 'US starter products are read-only. Save a personal copy to customise a product.' if regional_us.call && row['origin']=='imported'
          if UI.messagebox("Delete #{row['name']} from the library? Existing walls and presets will retain their material records.", MB_YESNO)==IDYES
            request('delete_material','id'=>identity)
            execute_library(dialog,embedded,"window.receiveLibrary(#{javascript(picker_rows.call)});window.libraryNotice('Material deleted from future selection. Existing walls and presets are unchanged.');")
          end
        rescue StandardError=>error
          execute_library(dialog,embedded,"window.libraryError(#{javascript(error.message)})")
        end
      end
      dialog.add_action_callback('libraryReady') do
        begin
          seed unless regional_us.call
          execute_library(dialog, embedded, "window.setPicker(#{javascript(target)},#{picker},#{javascript(category)});window.setLibraryRegion(#{javascript(regional_us.call ? "US Residential · Imperial" : "Australian catalogue")});window.receiveLibrary(#{javascript(picker_rows.call)})")
        rescue StandardError=>error
          execute_library(dialog, embedded, "window.libraryError(#{javascript(error.message)})")
        end
      end
      dialog.add_action_callback('useLibraryMaterial') do |_context,identity|
        begin
          raise 'This library is not selecting a construction material.' unless selection_callback
          row=browse_records(us:regional_us.call).find { |item| item['id']==identity }
          raise 'Choose a valid material.' unless row && (!record_ids || record_ids.include?(identity))
          raise 'This product is a reference only.' if row['reference_only'] == true
          raise 'This material does not match the requested construction layer.' if target && !Array(row['sbg_targets']).include?(target)
          selection_callback.call(row)
          dialog.close
        rescue StandardError=>error
          execute_library(dialog, embedded, "window.libraryError(#{javascript(error.message)})")
        end
      end
      dialog.add_action_callback('pickLibraryImage') do
        begin
          source=UI.openpanel('Choose material image','','Images|*.png;*.jpg;*.jpeg||')
          if source
            relative=copy_image(source)
            preview='file:///'+URI::DEFAULT_PARSER.escape(File.join(store_root,relative).tr('\\','/'))
            execute_library(dialog, embedded, "window.receiveImage(#{javascript(relative)},#{javascript(preview)})")
          end
        rescue StandardError=>error
          execute_library(dialog, embedded, "window.libraryError(#{javascript(error.message)})")
        end
      end
      dialog.add_action_callback('captureLibraryProfile') do
        begin
          model = Sketchup.active_model
          faces = model.selection.grep(Sketchup::Face)
          raise 'Select one closed SketchUp face with no holes.' unless faces.size==1 && faces.first.loops.size==1
          face = faces.first
          points = face.outer_loop.vertices.map { |vertex| vertex.position.transform(model.edit_transform) }
          normal = (points[1]-points[0]).cross(points[2]-points[0])
          normal = face.normal.transform(model.edit_transform) if normal.length < 0.000001
          normal.normalize!
          up = normal.cross(Z_AXIS.cross(normal))
          up = normal.cross(Y_AXIS.cross(normal)) if up.length < 0.000001
          up.normalize!
          across = up.cross(normal).normalize
          projected = points.map { |point| vector=point-points.first; [vector.dot(across)*25.4, vector.dot(up)*25.4] }
          xs,ys = projected.transpose
          outline = FloorOutline.validate(projected.map { |x,y| [x-xs.min,y-ys.min] })
          execute_library(dialog, embedded, "window.receiveLibraryProfile(#{javascript(outline)})")
        rescue StandardError=>error
          execute_library(dialog, embedded, "window.libraryError(#{javascript(error.message)})")
        end
      end
      dialog.add_action_callback('saveLibraryMaterial') do |_context,json|
        begin
          record=JSON.parse(json)
          if regional_us.call
            raise 'Use inches for US product dimensions.' unless record['dimension_units']=='in'
            record['country']='US'
          end
          save_profile_outline(record)
          unit=record.delete('texture_repeat_units')
          repeat=%w[width height].map { |axis| record.delete('texture_repeat_'+axis) }
          if repeat.any? { |value| value && value!='' }
            raise 'Supply a positive texture repeat width and optional height, with units.' unless (regional_us.call ? unit=='in' : %w[mm in].include?(unit)) && repeat[0].is_a?(Numeric) && repeat[0].finite? && repeat[0]>0 && (repeat[1].nil? || (repeat[1].is_a?(Numeric) && repeat[1].finite? && repeat[1]>0))
            record['texture_width']="#{repeat[0]}#{unit}"
            record['texture_height']="#{repeat[1]}#{unit}" if repeat[1]
          end
          saved=request('save_material','record'=>record)
          execute_library(dialog, embedded, "window.receiveLibrary(#{javascript(picker_rows.call)},#{javascript(saved['id'])})")
        rescue StandardError=>error
          execute_library(dialog, embedded, "window.libraryError(#{javascript(error.message)})")
        end
      end
    end
  end
end
