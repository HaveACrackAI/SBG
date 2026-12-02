# frozen_string_literal: true
require_relative 'roof_added_layers'
module SolidBuildingGroupBuild
  module BargeCapping
    extend self
    D='solid_building_group_build'
    def build(m,parent,p,r,z,ridge)
      return unless p.fetch('cover_type','Colorbond corrugated')=='Colorbond corrugated' && p.fetch('include_barge_cap',true)
      wing=Float(p.fetch('barge_wing_mm',160));overlap=Float(p.fetch('barge_overlap_mm',30))
      raise 'Invalid barge cap dimensions' unless wing.finite? && overlap.finite? && wing.between?(50,500) && overlap.between?(10,200)
      angle=p['pitch'].degrees;c=Math.cos(angle);t=Math.tan(angle)
      surface=p['chord_depth']/c/2+p['batten_depth']/c+(p['include_blanket'] ? p['blanket_installed_mm']/c : 0)+p['skin']+1+RoofAddedLayers.offset(p,'covering',face:'end',normal_z:c)/c
      # The drop bridges the sheet build-up then laps down the barge face.
      drop=[surface-95/c+overlap,overlap].max
      record=LibraryAdapter.texture_record(p['barge_material_id'] || p['roof_material_id'])
      colour=record && RoofDetails::COLOURS.find{|name,rgb|record['name'].include?(name)}
      mat=Catalogue.material(m,"SB Barge cap #{colour ? colour.first : 'selected finish'}",colour ? colour.last : [54,57,59])
      mat=RoofFinish.plain_material(m,RoofDetails.material_for(m,p,'barge','SB Barge cap',p['roof_material_id'])) if !p['roof_colour_id'].to_s.empty? && (p['barge_material_id'].to_s.empty? || p['barge_material_id']==p['roof_material_id'])
      x0,y0,x1,y1=r;e=p['overhang'];mid=(y0+y1)/2
      [[x0-e-11,1],[x1+e+11,-1]].each_with_index do |(x,sign),end_index|
        extension=11+p.fetch('gutter_projection_mm',50)
        [y0-e-extension,y1+e+extension].each_with_index do |edge,slope_index|
          section=[[0,0],[wing,0],[wing,-1],[1,-1],[1,-drop],[0,-drop]]
          profiles=[edge,mid].map{|y|section.map{|u,h|Geom::Point3d.new((x+sign*u).mm,y.mm,(ridge-(y-mid).abs*t+surface+h).mm)}}
          g=parent.entities.add_group;g.name="Barge capping — gable #{end_index+1}, slope #{slope_index+1}"
          g.layer=m.layers['SB_ROOF_BARGE_CAPPING'] || m.layers.add('SB_ROOF_BARGE_CAPPING')
          g.entities.add_face(profiles.first);g.entities.add_face(profiles.last)
          section.size.times{|i|j=(i+1)%section.size;g.entities.add_face(profiles[0][i],profiles[0][j],profiles[1][j],profiles[1][i])}
          g.entities.grep(Sketchup::Face).each{|f|f.material=mat;f.back_material=mat}
          raise 'Invalid barge cap solid' unless g.manifold?
          g.set_attribute(D,'role','barge_capping');g.set_attribute(D,'wing_mm',wing)
          g.set_attribute(D,'face_overlap_mm',overlap);g.set_attribute(D,'total_drop_mm',drop)
          g.set_attribute(D,'scope','Generic costing geometry; 1mm model shell; verify fabrication gauge, hems, laps and fixings')
        end
      end
    end
  end
end
