# frozen_string_literal: true
require_relative 'measurement_units'
module SolidBuildingGroupBuild
  module AnnotationStandard
    VERSION = 'SBG-approved-2026-09-16'.freeze
    LABEL_FONT = 'Arial Narrow'.freeze
    LABEL_BOLD = false
    LABEL_ITALIC = false
    # Approved Cordeaux plan lettering after the 2026-09-16 ten-percent
    # reduction. These are the nominal 3D-text heights; glyph bounds vary.
    ROOM_LABEL_HEIGHT_MM = 189.0
    OPENING_LABEL_HEIGHT_MM = 153.9
    LABEL_SIZE_REVISION = '2026-09-21-cordeaux-exact'.freeze
    DIMENSION_FONT = 'Arial Narrow'.freeze
    DIMENSION_SIZE = 5.0
    DIMENSION_STROKE = 0.06
    DIMENSION_RGB = [95,95,95].freeze
    ROOM_RGB = [0,0,0].freeze
    OPENING_RGB = [210,0,0].freeze

    def self.dimension_style(model = Sketchup.active_model)
      s=Layout::Style.new
      s.font_family=DIMENSION_FONT;s.font_size=DIMENSION_SIZE
      s.stroke_width=DIMENSION_STROKE;s.solid_filled=false
      s.text_color=Sketchup::Color.new(*DIMENSION_RGB)
      s.stroke_color=Sketchup::Color.new(*DIMENSION_RGB)
      imperial = MeasurementUnits.imperial?(model)
      s.set_dimension_units(imperial ? Layout::Style::ARCHITECTURAL_INCHES : Layout::Style::DECIMAL_MILLIMETERS, imperial ? 1.0/16 : 1.0)
      s.suppress_dimension_units=!imperial
      s
    end

    def self.verify_dimensions!(document)
      document.pages.each do |page|
        dimensions = []
        walk = lambda do |entities|
          entities.each do |entity|
            dimensions << entity if entity.is_a?(Layout::LinearDimension)
            walk.call(entity.entities) if entity.is_a?(Layout::Group)
          end
        end
        walk.call(page.entities)
        dimensions.each do |dim|
          s=dim.style
          valid=s.font_family==DIMENSION_FONT && (s.font_size-DIMENSION_SIZE).abs<0.01 &&
            (s.stroke_width-DIMENSION_STROKE).abs<0.001 && !s.solid_filled &&
            s.stroke_color.to_a==DIMENSION_RGB+[255] && s.text_color.to_a==DIMENSION_RGB+[255]
          raise "Unapproved dimension style on #{page.name}; stop and review" unless valid
        end
      end
      true
    end
  end
end
