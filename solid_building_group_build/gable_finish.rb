# frozen_string_literal: true
require 'json'
module SolidBuildingGroupBuild
  module CompoundRoof
    def self.gable_finish_values(parameters,panel)
      if panel.get_attribute(D,'role')=='insert_gable_cladding'
        index=Integer(panel.get_attribute(D,'insert_gable_index'))
        item=parameters.fetch('insert_gables').fetch(index)
        [item['material_id'] || parameters['gable_cladding_id'],item['colour_hex']]
      else
        key=panel.get_attribute(D,'perimeter_edge_index').to_s
        [parameters.fetch('gable_material_ids',{})[key] || parameters['gable_cladding_id'],parameters.fetch('gable_colour_hexes',{})[key]]
      end
    end

    def self.gable_finish_update(parameters,panel,material_id,colour)
      update=JSON.parse(parameters.to_json)
      if panel.get_attribute(D,'role')=='insert_gable_cladding'
        index=Integer(panel.get_attribute(D,'insert_gable_index'))
        update.fetch('insert_gables').fetch(index).merge!('material_id'=>material_id,'colour_hex'=>colour)
      else
        key=panel.get_attribute(D,'perimeter_edge_index').to_s
        (update['gable_material_ids']||={})[key]=material_id
        (update['gable_colour_hexes']||={})[key]=colour
      end
      update
    end

    def self.edit_gable_finish(roof,panel)
      raise 'Choose a gable cladding panel.' unless %w[gable_cladding insert_gable_cladding].include?(panel.get_attribute(D,'role'))
      model=Sketchup.active_model
      original=roof.get_attribute(D,'compound_parameters_json')
      parameters=JSON.parse(original)
      material_id,colour=gable_finish_values(parameters,panel)
      name=material_id && material_id!='match_wall' ? (LibraryAdapter.texture_record(material_id)&.fetch('name',nil) || material_id) : 'Match supporting wall finish'
      dialog=UI::HtmlDialog.new(dialog_title:'SBG — Edit selected gable finish',preferences_key:'sbg_gable_finish',width:540,height:350,resizable:true,scrollable:true)
      @gable_finish_editor=dialog
      data={'material_id'=>material_id || 'match_wall','colour'=>colour.to_s,'name'=>name}
      dialog.set_html(<<~HTML)
        <!doctype html><html><head><meta charset="utf-8"><style>body{font:15px Arial;padding:20px;color:#263238}button{padding:10px;margin:5px 5px 5px 0}#error{color:#a00}footer{margin-top:20px}</style></head><body>
        <h3>Selected gable finish</h3><p id="name"></p>
        <button onclick="sketchup.chooseMaterial()">Choose material</button><button onclick="choice.material_id='match_wall';choice.colour='';choice.name='Match supporting wall finish';render()">Match wall</button>
        <p>Paint colour <input id="colour" type="color" onchange="choice.colour=this.value"><button onclick="sketchup.chooseColour()">Choose from Colours</button><button onclick="choice.colour='';render()">Use material colour</button></p>
        <p id="error"></p><footer><button onclick="sketchup.cancel()">Cancel</button><button onclick="sketchup.applyFinish(JSON.stringify(choice))">Apply to this gable</button></footer>
        <script>let choice=#{ProjectLibrary.javascript(data)};function render(){document.getElementById('name').textContent=choice.name;document.getElementById('colour').value=choice.colour||'#ffffff'}function receiveGableChoice(data){Object.assign(choice,data);render()}function showError(text){document.getElementById('error').textContent=text}render();</script></body></html>
      HTML
      dialog.add_action_callback('cancel'){dialog.close}
      dialog.add_action_callback('chooseMaterial') do
        ProjectLibrary.choose(target:nil,category:'Cladding') do |record|
          dialog.execute_script("receiveGableChoice(#{ProjectLibrary.javascript({'material_id'=>record['id'],'name'=>record['name']})})") if dialog.visible?
        end
      end
      dialog.add_action_callback('chooseColour') do
        ProjectLibrary.choose(target:nil,category:'Colours') do |record|
          dialog.execute_script("receiveGableChoice(#{ProjectLibrary.javascript({'colour'=>WallLibrary.finish_colour(record)})})") if dialog.visible?
        end
      end
      dialog.add_action_callback('applyFinish') do |_,payload|
        begin
          raise 'Return to the original model outside group editing.' unless Sketchup.active_model==model && !model.active_path
          raise 'The roof changed. Reopen this gable editor.' unless roof.valid? && panel.valid? && roof.entities.include?(panel) && roof.get_attribute(D,'compound_parameters_json')==original
          values=JSON.parse(payload);id=values.fetch('material_id')
          raise 'Choose an available gable material.' unless id=='match_wall' || (id.is_a?(String) && LibraryAdapter.texture_record(id))
          hex=CladdingColour.validate(values['colour'])
          update=gable_finish_update(parameters,panel,id,hex)
          point=panel.bounds.center.transform(roof.transformation)
          SolidBuildingGroupBuild.with_operation('SBG edit selected gable finish') do
            material=gable_finish_material(model,update,id,point,hex)
            panel.entities.grep(Sketchup::Face).each{|face|face.material=material;face.back_material=material}
            panel.set_attribute(D,'material_id',material.get_attribute(D,'library_material_id') || id)
            panel.set_attribute(D,'finish_source',id=='match_wall' ? 'wall' : 'library')
            panel.set_attribute(D,'colour_hex',hex.to_s)
            roof.set_attribute(D,'compound_parameters_json',update.to_json)
          end
          dialog.close
        rescue StandardError=>error
          dialog.execute_script("showError(#{ProjectLibrary.javascript(error.message)})") if dialog.visible?
        end
      end
      dialog.show
      dialog
    end
  end
end
