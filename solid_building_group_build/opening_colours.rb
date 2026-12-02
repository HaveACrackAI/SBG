# frozen_string_literal: true
module SolidBuildingGroupBuild
  module OpeningColours
    extend self
    SLOTS = %w[frame jamb leaf garage].freeze

    def validate(spec)
      SLOTS.each do |slot|
        mode=spec["#{slot}_colour_mode"]
        next if mode.nil?
        raise ArgumentError,'Choose Original or Painted for the opening finish.' unless %w[Original Painted].include?(mode)
        hex=spec["#{slot}_colour_hex"].to_s
        raise ArgumentError,'Choose a valid opening colour.' if mode=='Painted' && !hex.match?(/\A#[0-9a-f]{6}\z/i)
      end
      spec
    end

    def attach(dialog, callback)
      dialog.add_action_callback(callback) do |_,slot|
        begin
          raise 'Unknown opening colour.' unless SLOTS.include?(slot)
          ProjectLibrary.choose(target:nil,category:'Colours') do |record|
            choice={'id'=>record['id'],'name'=>record['name'],'hex'=>WallLibrary.finish_colour(record)}
            dialog.execute_script("receiveOpeningColour(#{ProjectLibrary.javascript(slot)},#{ProjectLibrary.javascript(choice)})") if dialog.visible?
          end
        rescue StandardError=>error
          UI.messagebox("SBG opening colour: #{error.message}")
        end
      end
    end

    def material(model,spec,slot,source)
      return source unless spec["#{slot}_colour_mode"]=='Painted'
      validate(spec)
      hex=spec.fetch("#{slot}_colour_hex").downcase
      name="#{source.name} — #{hex} [opening colour]"
      existing=model.materials[name]
      return existing if existing
      result=model.materials.add(name)
      if source.texture
        path=CladdingColour.paint_texture(source.texture.filename,hex)
        result.texture=path
        result.texture.size=[source.texture.width,source.texture.height]
      else
        result.color=Sketchup::Color.new(*hex.delete_prefix('#').scan(/../).map { |channel|channel.to_i(16) })
      end
      result.alpha=source.alpha
      result.set_attribute(Generators::DICTIONARY,'opening_colour_hex',hex)
      result
    end

    def frame(model,spec)
      material(model,spec,'frame',Catalogue.window_frame_material(model,spec.fetch('frame_finish','Ultra Silver Gloss')))
    end
  end
end
