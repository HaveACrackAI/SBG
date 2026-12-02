# frozen_string_literal: true
require 'json'
require_relative 'roof_added_layers'
module SolidBuildingGroupBuild
  # Construction recipes exclude footprint, host and geometric editing settings.
  module RoofLibrary
    extend self
    FIELDS = {
      'roof_material_id'=>['Roof covering','roof.covering'],
      'roof_insulation_material_id'=>['Blanket insulation / Anticon','roof.insulation'],
      'roof_sarking_material_id'=>['Sarking / membrane','roof.membrane'],
      'roof_battens_material_id'=>['Battens','roof.battens'],
      'roof_framing_material_id'=>['Framing','roof.framing'],
      'roof_lining_material_id'=>['Eaves / ceiling lining','ceiling.lining'],
      'fascia_material_id'=>['Fascia','roof.fascia'],
      'gutter_material_id'=>['Gutter','roof.metal']
    }.freeze
    COLOUR_FIELDS = {'roof_material_id'=>'roof_colour_id','fascia_material_id'=>'fascia_colour_id','gutter_material_id'=>'gutter_colour_id'}.freeze
    KEYS = (FIELDS.keys + COLOUR_FIELDS.values + %w[show_cover show_blanket roof_recorded_layers roof_layer_enabled roof_layer_thickness_mm blanket_mm blanket_installed_mm roof_insulation_applied layer_stack]).freeze

    def apply(parameters, values)
      raise 'Roof construction must be an object' unless values.is_a?(Hash)
      update = JSON.parse(values.select { |key, _| KEYS.include?(key) }.to_json)
      FIELDS.each_key do |key|
        next unless update.key?(key)
        raise 'Invalid material identifier' unless update[key].nil? || update[key].is_a?(String)
      end
      COLOUR_FIELDS.each_value do |key|
        next unless update.key?(key)
        value=update[key]
        raise 'Invalid roof colour choice' unless value.nil? || (value.is_a?(String) && value.length<=200 && (!value.start_with?('#') || value.match?(/\A#[0-9a-fA-F]{6}\z/)))
        raise 'The roof cannot match its own colour' if key=='roof_colour_id' && value=='match_roof'
      end
      %w[show_cover show_blanket].each do |key|
        raise 'Draw choices must be true or false' if update.key?(key) && ![true,false].include?(update[key])
      end
      if update.key?('roof_layer_enabled')
        flags=update['roof_layer_enabled']
        raise 'Invalid roof layer inclusion' unless flags.is_a?(Hash) && flags.all?{|key,value|FIELDS.key?(key) && [true,false].include?(value)}
      end
      if update.key?('roof_layer_thickness_mm')
        depths=update['roof_layer_thickness_mm']
        raise 'Invalid roof layer sizes' unless depths.is_a?(Hash) && depths.all?{|key,value|FIELDS.key?(key) && value.is_a?(Numeric) && value.finite? && value>=0}
      end
      nominal=update.dig('roof_layer_thickness_mm','roof_insulation_material_id')
      update['blanket_mm']=nominal if nominal && nominal!=parameters.dig('roof_layer_thickness_mm','roof_insulation_material_id')
      %w[blanket_mm blanket_installed_mm].each do |key|
        next unless update.key?(key)
        amount=Float(update[key])
        raise 'Blanket thickness must be positive and finite' unless amount.finite? && amount>0
        update[key]=amount
      end
      if update.key?('blanket_mm') && !update.key?('blanket_installed_mm')
        update['blanket_installed_mm']=[parameters.fetch('blanket_installed_mm',10).to_f,update['blanket_mm']].min
      end
      if update.key?('roof_insulation_material_id') && update['roof_insulation_material_id']!=parameters['roof_insulation_material_id'] || nominal && nominal!=parameters.dig('roof_layer_thickness_mm','roof_insulation_material_id')
        update['roof_insulation_applied']=true
      end
      raise 'Invalid insulation draw choice' if update.key?('roof_insulation_applied') && ![true,false].include?(update['roof_insulation_applied'])
      if update.key?('roof_recorded_layers')
        rows = update['roof_recorded_layers']
        raise 'Invalid recorded layers' unless rows.is_a?(Array) && rows.length <= 100
        rows.each do |row|
          raise 'Recorded layers need a name' unless row.is_a?(Hash) && row['name'].is_a?(String) && !row['name'].strip.empty?
          raise 'Choose drawn or recorded representation' unless %w[drawn recorded].include?(row['representation'])
          depth = Float(row.fetch('thickness_mm',0))
          raise 'Invalid layer thickness' unless depth.finite? && depth >= 0
          position=row.fetch('position','above_framing')
          raise 'Invalid recorded layer position' unless position.is_a?(String) && !position.empty? && position.length<=100
          enabled=row.fetch('enabled',true)
          raise 'Invalid recorded layer inclusion' unless [true,false].include?(enabled)
          raise 'Drawn layers need positive thickness and a library material' if row['representation']=='drawn' && (depth<=0 || row['material_id'].to_s.empty?)
          raise 'Choose a supported drawn layer position' if row['representation']=='drawn' && !(%w[above_covering above_framing within_framing below_framing].include?(position) || (values['layer_stack'] && %w[before:blanket before:covering].include?(position)))
          row['position']=position;row['enabled']=enabled
          row['thickness_mm'] = depth
        end
      end
      result=parameters.merge(update)
      result.delete('layer_stack') if update.key?('layer_stack') && update['layer_stack'].nil?
      RoofAddedLayers.stack(result,normal_z:Math.cos(result.fetch('pitch',result.fetch('pitch_degrees',0)).to_f*Math::PI/180)) if result['layer_stack']
      result
    end

    def material_target(key)
      return FIELDS.fetch(key)[1] if FIELDS.key?(key)
      return nil if key.is_a?(String) && key.start_with?('recorded:') && key.length.between?(10,150)
      raise 'Unknown roof material slot'
    end

    def presets
      ProjectLibrary.request('list_presets').select { |row| row['category'] == 'roof' && row.dig('specification','kind') == 'roof' }
    end

    def preset_choices(parameters, values)
      apply(parameters,values).slice(*KEYS)
    end

    def retain_selected(rows, ids)
      extra=Array(ids).compact.reject { |id| id.to_s.empty? }.map do |id|
        rows.find { |row| row['id']==id } || LibraryAdapter.texture_record(id) || {'id'=>id,'name'=>"Unavailable library material (#{id})"}
      end
      (rows+extra).uniq { |row| row['id'] }
    end

    def show(parameters, cover_control: true, blanket_control: true, finish_controls: true, defaults_editor: false, ceiling_roof: nil, &accepted)
      original = JSON.parse(parameters.to_json)
      model = Sketchup.active_model
      @dialog&.close
      dialog = UI::HtmlDialog.new(dialog_title:'SBG Roof Construction',preferences_key:'sbg_roof_library',width:800,height:740,resizable:true,scrollable:true)
      @dialog = dialog
      fields=FIELDS.reject { |key,_| !finish_controls && %w[fascia_material_id gutter_material_id].include?(key) }
      data = {parameters:original,fields:fields,presets:presets,defaults_editor:defaults_editor,cover_control:cover_control,blanket_control:blanket_control,units:MeasurementUnits.imperial? ? 'imperial' : 'metric',
        colour_fields:COLOUR_FIELDS.select{|key,_|fields.key?(key)},materials:ProjectLibrary.ui_records.map { |row| row.slice('id','name','preview_image','thickness','height','dimension_units','category','subgroup','brand','colour','material_rgb') }}
      template = File.read(File.join(__dir__,'ui','roof_library.html')).sub('/*ORDERED_LAYERS*/',File.read(File.join(__dir__,'ui','ordered_layers.js')))
      units=File.read(File.join(__dir__,'ui','measurement_units.js'))
      if ceiling_roof
        controls = '<section><h3>Eaves and lining</h3><button onclick="sketchup.set_covered_ceiling()">Set ceiling from face</button>'
        if parameters[RoofCeilingLining::KEY]
          controls += '<button onclick="sketchup.choose_covered_lining()">Choose lining</button><button onclick="sketchup.clear_covered_ceiling()">Clear ceiling</button>'
        end
        template = template.sub('</body>', controls + '</section></body>')
        CompoundRoof.attach_covered_ceiling_callbacks(dialog, ceiling_roof, parameters)
      end
      dialog.set_html(template.sub('/*ROOF_DATA*/',"#{units}\nwindow.roofData=#{ProjectLibrary.javascript(data)};"))
      dialog.add_action_callback('close') { dialog.close }
      attach_colours(dialog)
      dialog.add_action_callback('choose_roof_material') do |_, key|
        target=material_target(key)
        ProjectLibrary.choose(target:target,category:(key=='roof_sarking_material_id' ? 'Insulation' : (key=='roof_battens_material_id' ? 'Framing' : nil))) do |record|
          display=ProjectLibrary.ui_records.find { |row| row['id']==record['id'] } || record
          dialog.execute_script("receiveMaterial(#{ProjectLibrary.javascript(key)},#{ProjectLibrary.javascript(display)})") if dialog.visible?
        end
      rescue StandardError=>error
        dialog.execute_script("showError(#{ProjectLibrary.javascript(error.message)})") if dialog.visible?
      end
      dialog.add_action_callback('save_roof_preset') do |_, payload|
        value=JSON.parse(payload)
        name=value.fetch('name').to_s.strip
        raise 'Name the preset' if name.empty?
        choices=preset_choices(original,value.fetch('values'))
        ProjectLibrary.request('save_preset','record'=>{'name'=>name,'category'=>'roof','specification'=>{'kind'=>'roof','choices'=>choices}})
        dialog.execute_script("receivePresets(#{ProjectLibrary.javascript(presets)})")
      rescue StandardError=>error
        dialog.execute_script("showError(#{ProjectLibrary.javascript(error.message)})")
      end
      dialog.add_action_callback('apply_roof_library') do |_, payload|
        values=JSON.parse(payload)
        values.delete('fascia_material_id') unless finish_controls
        values.delete('gutter_material_id') unless finish_controls
        values.delete('fascia_colour_id') unless finish_controls
        values.delete('gutter_colour_id') unless finish_controls
        values.delete('show_cover') unless cover_control
        values.delete('show_blanket') unless blanket_control
        updated=apply(original,values)
        raise 'Return to the original model and exit group editing first' unless Sketchup.active_model==model && !model.active_path
        dialog.close
        accepted.call(updated)
      rescue StandardError=>error
        if dialog.visible?
          dialog.execute_script("showError(#{ProjectLibrary.javascript(error.message)})")
        else
          UI.messagebox("SBG roof construction: #{error.message}")
        end
      end
      dialog.show
      dialog
    end

    def inline_editor(parameters)
      fields=FIELDS.reject{|key,_|%w[fascia_material_id gutter_material_id roof_lining_material_id].include?(key)}
      data={parameters:parameters,fields:fields,presets:presets,cover_control:false,blanket_control:true,
        colour_fields:COLOUR_FIELDS,embedded:true,units:MeasurementUnits.imperial? ? 'imperial' : 'metric',materials:ProjectLibrary.ui_records}
      template=File.read(File.join(__dir__,'ui','roof_library.html')).sub('/*ORDERED_LAYERS*/',File.read(File.join(__dir__,'ui','ordered_layers.js')))
      body=template[/<body>(.*?)<script>/m,1].sub('<h2>Roof construction</h2>','').sub(/<footer>.*?<\/footer>/m,'')
      body=body.sub(/<p class="note">Choose construction materials.*?<\/p>/m,'')
      script=template[/<script>(.*?)<\/script>/m,1].sub('/*ROOF_DATA*/',"const roofData=#{ProjectLibrary.javascript(data)};")
      css=template[/<style>(.*?)<\/style>/m,1]
      css=css.gsub(/([^{}]+)\{([^{}]*)\}/){selectors=Regexp.last_match(1);rules=Regexp.last_match(2); selectors.split(',').map{|selector| selector.strip=='body' ? '#roofConstructionRoot' : '#roofConstructionRoot '+selector.strip}.join(',')+'{'+rules+'}'}
      css+=' #roofConstructionRoot footer{display:none}'
      %Q{<div id="roofConstructionRoot"><style>#{css}</style>#{body}</div><script>#{script}</script>}
    end

    def attach(dialog, parameters, cover_control: false)
      attach_colours(dialog)
      dialog.add_action_callback('choose_roof_material') do |_,key|
        target=material_target(key)
        category=key=='roof_sarking_material_id' ? 'Insulation' : (key=='roof_battens_material_id' ? 'Framing' : nil)
        ProjectLibrary.choose(target:target,category:category) do |record|
          display=ProjectLibrary.ui_records.find{|row|row['id']==record['id']} || record
          dialog.execute_script("receiveMaterial(#{ProjectLibrary.javascript(key)},#{ProjectLibrary.javascript(display)})") if dialog.visible?
        end
      rescue StandardError=>error
        dialog.execute_script("showError(#{ProjectLibrary.javascript(error.message)})") if dialog.visible?
      end
      dialog.add_action_callback('save_roof_preset') do |_,payload|
        data=JSON.parse(payload);name=data.fetch('name').to_s.strip
        raise 'Name the preset' if name.empty?
        ProjectLibrary.request('save_preset','record'=>{'name'=>name,'category'=>'roof','specification'=>{'kind'=>'roof','choices'=>preset_choices(parameters,data.fetch('values'))}})
        dialog.execute_script("receivePresets(#{ProjectLibrary.javascript(presets)})")
      rescue StandardError=>error
        dialog.execute_script("showError(#{ProjectLibrary.javascript(error.message)})")
      end
      dialog.add_action_callback('roof_library') do |_, payload|
        # Keep unsaved roof geometry fields in their original editor.
        current = parameters.merge(JSON.parse(payload))
        show(current,cover_control:cover_control) do |updated|
          choices=updated.select { |key,_| KEYS.include?(key) }
          dialog.execute_script("receiveRoofConstruction(#{ProjectLibrary.javascript(choices)})") if dialog.visible?
        end
      rescue StandardError=>error
        UI.messagebox("SBG roof library: #{error.message}")
      end
    end

    def attach_colours(dialog)
      dialog.add_action_callback('choose_roof_colour') do |_,key|
        raise 'Unknown roof colour slot' unless COLOUR_FIELDS.value?(key)
        ProjectLibrary.choose(target:nil,category:'Colours') do |record|
          raise 'Choose a colour from Colours' unless record['category']=='Colours'
          dialog.execute_script("receiveRoofColour(#{ProjectLibrary.javascript(key)},#{ProjectLibrary.javascript(record)})") if dialog.visible?
        end
      rescue StandardError=>error
        dialog.execute_script("showError(#{ProjectLibrary.javascript(error.message)})") if dialog.visible?
      end
    end
  end
end
