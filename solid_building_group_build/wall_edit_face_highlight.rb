# frozen_string_literal: true
module SolidBuildingGroupBuild
  module WallEditFaceHighlight
    def draw_segment(view,item,colour,width)
      super
      return unless item
      # Preserve the accepted top-strip selection in plan views.
      return if view.camera.direction.dot(Z_AXIS).abs>0.98
      wall,index=item.values_at(:wall,:index)
      return unless wall.valid?
      helper=ToolPalette::Picker.new('')
      wall.entities.grep(Sketchup::Group).each do |part|
        next unless part.get_attribute(SegmentWalls::D,'wall_segment_index')==index
        next if part.hidden? || !part.layer.visible?
        faces,_=helper.geometry(part,wall.transformation*part.transformation)
        view.drawing_color=Sketchup::Color.new(colour.red,colour.green,colour.blue,75)
        faces.each{|points|view.draw(GL_POLYGON,points) if points.length>=3}
      end
    end
  end
end
klass=SolidBuildingGroupBuild::SegmentWalls::MultiEditTool
klass.prepend(SolidBuildingGroupBuild::WallEditFaceHighlight) unless klass.ancestors.include?(SolidBuildingGroupBuild::WallEditFaceHighlight)
