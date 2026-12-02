# frozen_string_literal: true
require_relative 'roof_added_layers'
require_relative 'measurement_units'
require_relative 'tag_standard'

module SolidBuildingGroupBuild
  module HipRoof
    extend self

    # Rectangular, equal-pitch hip envelope. Dimensions are explicit mm.
    # The shell is one closed solid: adjacent pitches share hip/ridge edges.
    def build(model, parameters, parent = nil)
      p = parameters.transform_keys(&:to_s)
      length, width, thickness = %w[length_mm width_mm thickness_mm].map { |key| Float(p.fetch(key)) }
      pitch = Float(p.fetch('pitch_degrees'))
      family = p.fetch('family', 'hipped')
      raise ArgumentError, 'Roof family must be hipped, gable, skillion or flat.' unless %w[hipped gable skillion flat].include?(family)
      pitch = 0.0 if family == 'flat'
      raise ArgumentError, 'Positive dimensions and pitch below 80 degrees are required.' unless [length, width, thickness].all? { |n| n.finite? && n > 0 } && pitch.finite? && pitch >= 0 && pitch < 80
      raise ArgumentError, 'A pitched roof needs a pitch greater than zero.' if family != 'flat' && pitch.zero?
      p['family'] = family
      p['pitch_degrees'] = pitch
      origin = p.fetch('origin_mm', [0, 0, 0]).map { |n| Float(n).mm }
      origin[2] += (RoofAddedLayers.offset(p,'covering',face:'end',normal_z:Math.cos(pitch.degrees))/Math.cos(pitch.degrees)).mm
      rotation = Float(p.fetch('rotation_degrees', 0)).degrees
      transform = Geom::Transformation.translation(origin) * Geom::Transformation.rotation(ORIGIN, Z_AXIS, rotation)
      # Work along the longer dimension, including the square/pyramid case.
      swap = family == 'hipped' && width > length
      long, short = (swap ? [width, length] : [length, width]).map(&:mm)
      rise = short / 2 * Math.tan(pitch.degrees)
      point = lambda { |x,y,z| Geom::Point3d.new(*(swap ? [y,x,z] : [x,y,z])).transform(transform) }
      a = point.call(0,0,0); b = point.call(long,0,0)
      c = point.call(long,short,0); d = point.call(0,short,0)
      r0 = point.call(short/2,short/2,rise)
      r1 = point.call(long-short/2,short/2,rise)
      patches = if family == 'flat'
                  [[a,b,c,d]]
                elsif family == 'skillion'
                  c = point.call(long,short,2*rise)
                  d = point.call(0,short,2*rise)
                  [[a,b,c,d]]
                elsif family == 'gable'
                  r0 = point.call(0,short/2,rise)
                  r1 = point.call(long,short/2,rise)
                  [[a,b,r1,r0],[r0,r1,c,d]]
                elsif (length - width).abs < 0.01
                  [[a,b,r0],[b,c,r0],[c,d,r0],[d,a,r0]]
                else
                  [[a,b,r1,r0],[b,c,r1],[c,d,r0,r1],[d,a,r0]]
                end
      group = parent || model.entities.add_group
      group.entities.clear! if parent
      group.name = "SB Roof - #{family.capitalize}"
      TagStandard.container(group)
      material = p['roof_material_id'] ? RoofDetails.material_for(model,p,'roof','SB Roof covering') : Catalogue.material(model, 'SB Colorbond Monument', [54,57,59])
      drop = Geom::Vector3d.new(0,0,-thickness.mm)
      patches.each do |vertices|
        top = group.entities.add_face(vertices)
        top.reverse! if top.normal.z < 0
        bottom = group.entities.add_face(vertices.map { |v| v + drop })
        bottom.reverse! if bottom.normal.z > 0
      end
      perimeter = family == 'gable' ? [a,b,r1,c,d,r0] : [a,b,c,d]
      perimeter.each_with_index do |v,i|
        next_v = perimeter[(i+1)%perimeter.length]
        group.entities.add_face(v,next_v,next_v+drop,v+drop)
      end
      group.entities.grep(Sketchup::Face).each { |f| f.material = material; f.back_material = material }
      group.set_attribute(Generators::DICTIONARY, 'kind', "#{family}_roof")
      group.set_attribute(Generators::DICTIONARY, 'roof_envelope_version', 1)
      group.set_attribute(Generators::DICTIONARY, 'parameters_json', p.to_json)
      group.set_attribute(Generators::DICTIONARY, 'scope', 'roof envelope; framing and drainage pending')
      RoofAddedLayers.build(model,group,p,ordered_supported:true,ordered_outline:[a,b,c,d].map{|point|[point.x.to_mm,point.y.to_mm]})
      group
    end

    def edit_dialog(group = nil)
      return GableRoof.start unless group
      return CompoundRoof.edit(group) if group.get_attribute(Generators::DICTIONARY, 'compound_roof_version')
      return GableRoof.edit(group) if group && group.get_attribute(Generators::DICTIONARY, 'gable_assembly_version')
      p = group ? JSON.parse(group.get_attribute(Generators::DICTIONARY, 'parameters_json')) : {
        'family' => 'hipped', 'length_mm' => 10000, 'width_mm' => 7000,
        'thickness_mm' => 35, 'pitch_degrees' => 22.5, 'origin_mm' => [0,0,2700], 'rotation_degrees' => 0
      }
      fields = ['Roof shape', 'Length (mm)', 'Width (mm)', 'Envelope thickness (mm)', 'Pitch (degrees; ignored for flat)', 'Origin X (mm)', 'Origin Y (mm)', 'Eave height Z (mm)', 'Rotation (degrees)']
      values = [p.fetch('family','hipped'),p['length_mm'],p['width_mm'],p['thickness_mm'],p['pitch_degrees'],*p.fetch('origin_mm',[0,0,0]),p.fetch('rotation_degrees',0)]
      input = MeasurementUnits.inputbox(fields, values, ['hipped|gable|skillion|flat','','','','','','','',''], 'SBG roof envelope — framing not included', lengths: [1,2,3,5,6,7])
      return unless input
      updated = p.merge('family'=>input[0], 'length_mm'=>input[1], 'width_mm'=>input[2], 'thickness_mm'=>input[3], 'pitch_degrees'=>input[4], 'origin_mm'=>input[5..7], 'rotation_degrees'=>input[8])
      RoofLibrary.show(updated,cover_control:false,blanket_control:false,finish_controls:false) do |construction|
        SolidBuildingGroupBuild.with_operation('SBG roof envelope') { |model| build(model, construction, group) }
      end
    end

    def install_menu(menu = nil)
      return if @menu_installed
      return unless menu
      SolidBuildingGroupBuild.add_menu_command(menu, 'Create parametric roof envelope', 'roof.svg') { edit_dialog }
      SolidBuildingGroupBuild.add_menu_command(menu, 'Create framed gable roof', 'roof.svg') { GableRoof.start }
      UI.add_context_menu_handler do |menu|
        roof = Sketchup.active_model.selection.grep(Sketchup::Group).find { |g| g.get_attribute(Generators::DICTIONARY, 'roof_envelope_version') }
        menu.add_item('SBG — Edit roof envelope') { edit_dialog(roof) } if roof
      end
      @menu_installed = true
    end
  end
end
