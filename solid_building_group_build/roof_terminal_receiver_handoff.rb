# Measured receiver routing only; existing fitters and clipping remain authoritative.
# Original terminal builder, strict stock proof, and clipper are never replaced.
require 'json'
require 'digest'
module SolidBuildingGroupBuild
module RoofTerminalReceiverHandoff
  extend self
  KEY='_measured_terminal_receiver_contract'.freeze
  NO_ENTRY='High hip terminal has no finite receiving entry face'.freeze
  FIELD_KEYS=%i[id axis construction_axis min max virtual_min virtual_max control body_regions height_regions height_controls height_network hip_courses hip_wall_terminals hip_internal_terminals regional_parent_regions overbuild_regions].freeze
  def canonical(value)
    case value
    when Hash;value.map{|key,item|[key.to_s,canonical(item)]}.sort.to_h
    when Array;value.map{|item|canonical(item)}
    when Symbol;value.to_s
    else;value
    end
  end
  def identity(fields,physical,network)
    geometry=physical.reject{|key,_|%w[show_framing framing_status].include?(key.to_s)}
    Digest::SHA256.hexdigest(JSON.generate(canonical(fields:fields.map{|field|FIELD_KEYS.to_h{|key|[key,field[key]]}},physical:geometry,network:network)))
  end
  def build_contract(plan:,parameters:,network:,source_proof:)
    fields=plan.fetch(:fields);proof=canonical(source_proof)
    raise ArgumentError,'Measured source-envelope proof required' unless proof.is_a?(Hash) && proof['affine_domain_coverage']==true &&
      proof['accepted_cells'].is_a?(Integer) && proof['accepted_cells']>0 && proof['retained_controls']==fields.length &&
      proof['raw_controls'].is_a?(Integer) && proof['raw_controls']>=fields.length
    ids=fields.map{|field|field.fetch(:id)}
    valid_sources=!ids.empty? && ids.all?{|id|id.is_a?(Integer)} && ids.uniq==ids &&
      fields.all? do |field|
        control=field[:control]
        [0,1].include?(field[:axis]) && [0,1].include?(field[:construction_axis]) && control.is_a?(Hash) &&
          %w[ridge wall wall_peak].include?(control[:source].to_s) && %i[a b].all?{|key|control[key].is_a?(Array) && control[key].length==2 && control[key].all?{|v|v.is_a?(Numeric) && v.finite?}} &&
          control[:height].is_a?(Numeric) && control[:height].finite? && control[:height]>0
      end
    raise ArgumentError,'Unique measured source identities required' unless valid_sources
    {schema_version:1,source_proof:proof,identity:identity(fields,parameters,network)}
  end
  def admitted?(parameters)
    contract=parameters[KEY];return false unless contract.is_a?(Hash) && contract[:schema_version]==1
    fields=parameters['_abutment_section_fields'];physical=parameters['_abutment_physical_parameters'];network=parameters['_abutment_physical_network']
    return false unless fields.is_a?(Array) && physical.is_a?(Hash) && network.is_a?(Hash)
    expected=build_contract(plan:{fields:fields},parameters:physical,network:network,source_proof:contract[:source_proof])
    canonical(contract)==canonical(expected)
  rescue ArgumentError,KeyError,TypeError,NoMethodError,JSON::GeneratorError
    false
  end
  def resolve(planner,part,receiver,outside,dictionary,parameters)
    planner.abutment_terminal_plane(part,receiver,outside,dictionary)
  rescue RuntimeError=>original
    raise unless original.message==NO_ENTRY && admitted?(parameters)
    stock=planner.abutment_stock_terminal_fit(part,receiver,dictionary)
    raise original unless stock.is_a?(Array) && stock.length==2
    plane,far=stock
    finite=->(values,length){values.is_a?(Array) && values.length==length && values.all?{|v|v.is_a?(Numeric) && v.finite?}}
    raise original unless finite.call(plane,4) && finite.call(far,3) && plane.first(3).sum{|v|v*v}>1.0e-12
    begin
      ends=JSON.parse(part.get_attribute(dictionary,'member_coordinates_json'))
    rescue JSON::ParserError,TypeError
      raise original
    end
    raise original unless ends.is_a?(Array) && ends.length==2 && ends.all?{|point|finite.call(point,3)} &&
      ends.count{|point|Math.sqrt(point.zip(far).sum{|a,b|(a-b)**2})<=1.0e-6}==1 &&
      plane.first(3).zip(far).sum{|a,b|a*b}+plane[3]>1.0e-6
    plane
  end
end
end
