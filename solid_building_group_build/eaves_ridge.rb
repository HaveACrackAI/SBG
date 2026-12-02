# frozen_string_literal: true
require_relative 'roof_added_layers'
require_relative 'measurement_units'
require_relative 'eaves_quad'
module SolidBuildingGroupBuild
  module EavesRidge
    extend self
    D='solid_building_group_build'
    def sheet(parent,name,points,thickness,mat,tag)
      g=parent.entities.add_group;g.name=name
      g.layer=Sketchup.active_model.layers[tag] || Sketchup.active_model.layers.add(tag)
      vertices=points.map{|p|Geom::Point3d.new(p.map(&:mm))}
      f=g.entities.add_face(vertices);f.reverse! if f.normal.z<0
      f.pushpull(-thickness.mm)
      g.entities.grep(Sketchup::Face).each{|face|face.material=mat;face.back_material=mat}
      raise "Invalid sheet: #{name}" unless g.manifold?
      g.set_attribute(D,'thickness_mm',thickness);g
    end
    def build(m,g,p,r,z,ridge)
      x0,y0,x1,y1=r;e=p['overhang'];angle=p['pitch'].degrees;t=Math.tan(angle);c=Math.cos(angle)
      mid=(y0+y1)/2;style=p.fetch('eave_style','Square');thick=Float(p.fetch('eave_sheet_mm',4.5))
      raise 'Choose Square or Raked eaves' unless %w[Square Raked].include?(style)
      raise 'Eaves sheet must be 1–25mm' unless thick.finite? && thick.between?(1,25)
      raise 'Eaves need at least 60mm overhang' if e<60
      level=z-e*t-115
      if p.fetch('include_eaves',true)
        mat=Catalogue.material(m,'SB Eaves FC lining — painted white',[235,235,230])
        # Each panel is a real sheet. 2400mm is a modelling stock-length allowance.
        [-1,1].each do |side|
          outer=side<0 ? y0-e+10 : y1+e-10
          inner=side<0 ? y0-30 : y1+30
          inner_z=style=='Raked' ? level+(e-40)*t : level
          EavesQuad.run(m,g,p,[[x0-30,inner,inner_z-thick],[x1+30,inner,inner_z-thick]],[0,side])
          x=x0-30;index=1
          while x<x1+30-0.01
            finish=[x+2400,x1+30].min
            sheet(g,"#{style} eaves sheet #{side}:#{index}",[[x,outer,level],[finish,outer,level],[finish,inner,inner_z],[x,inner,inner_z]],thick,mat,'SB_ROOF_EAVES_LINING')
            x=finish;index+=1
          end
        end
        # Gable verge lining is square across its width and follows the gable
        # longitudinally; it is independent of the side-eaves rake option.
        [[x0-e+10,x0-30],[x1+30,x1+e-10]].each_with_index do |(a,b),end_index|
          wall_x=end_index==0 ? b : a
          edge_z=level+(e-40)*t-thick
          EavesQuad.run(m,g,p,[[wall_x,y0-30,edge_z],[wall_x,mid,level+((y1-y0)/2+e-10)*t-thick],[wall_x,y1+30,edge_z]],[end_index==0 ? -1 : 1,0])
          [-1,1].each do |side|
            start=side<0 ? y0-e+10 : y1+e-10
            n=(((mid-start).abs/c)/2400).ceil
            n.times do |i|
              ya=start+(mid-start)*i/n;yb=start+(mid-start)*(i+1)/n
              za=level+((y1-y0)/2+e-10-(ya-mid).abs)*t
              zb=level+((y1-y0)/2+e-10-(yb-mid).abs)*t
              sheet(g,"Boxed gable verge sheet #{end_index+1}:#{side}:#{i+1}",[[a,ya,za],[b,ya,za],[b,yb,zb],[a,yb,zb]],thick,mat,'SB_ROOF_EAVES_LINING')
            end
          end
        end
        if style=='Square'
          [x0-30,x1+30].each_with_index do |x,i|
            [-1,1].each do |side|
              outer=side<0 ? y0-e+10 : y1+e-10;inner=side<0 ? y0-30 : y1+30
              sheet(g,"Square eaves boxed return #{i}:#{side}",[[x,outer,level],[x,inner,level],[x,inner,level+(e-40)*t]],thick,mat,'SB_ROOF_EAVES_LINING')
            end
          end
        end
      end
      return unless p.fetch('include_ridge_cap',true)
      wing=Float(p.fetch('ridge_wing_mm',200))
      raise 'Ridge wing must be 50–500mm' unless wing.finite? && wing.between?(50,500)
      top=ridge+p['chord_depth']/c/2+p['batten_depth']/c+(p['include_blanket'] ? p['blanket_installed_mm']/c : 0)+p['skin']+2+RoofAddedLayers.offset(p,'covering',face:'end',normal_z:c)/c
      dy=wing*c;drop=wing*Math.sin(angle)
      profile=[[-dy,top-drop],[0,top],[dy,top-drop],[dy,top-drop-1],[0,top-1],[-dy,top-drop-1]]
      cap=g.entities.add_group;cap.name='Ridge capping — folded metal, generic';cap.layer=m.layers['SB_ROOF_RIDGE_CAPPING'] || m.layers.add('SB_ROOF_RIDGE_CAPPING')
      f=cap.entities.add_face(profile.map{|y,h|[x0-e,mid+y,h].map(&:mm)})
      f.reverse! if f.normal.x<0;f.pushpull((x1-x0+2*e).mm)
      record=LibraryAdapter.texture_record(p['roof_material_id'])
      colour=record && RoofDetails::COLOURS.find{|name,rgb|record['name'].include?(name)}
      mat=Catalogue.material(m,"SB Ridge cap #{colour ? colour.first : 'selected finish'}",colour ? colour.last : [54,57,59])
      mat=RoofFinish.plain_material(m,RoofDetails.material_for(m,p,'roof','SB Ridge cap')) unless p['roof_colour_id'].to_s.empty?
      cap.entities.grep(Sketchup::Face).each{|face|face.material=mat;face.back_material=mat}
      raise 'Invalid ridge cap solid' unless cap.manifold?
      cap.set_attribute(D,'scope','Generic folded cap; laps, closures and fixings not detailed')
    end
    def settings(p)
      v=MeasurementUnits.inputbox(['Side eaves detail','Include eaves lining','FC sheet thickness (mm)','Include ridge capping','Ridge wing each side (mm)'],
        [p.fetch('eave_style','Square'),p.fetch('include_eaves',true) ? 'Yes' : 'No',p.fetch('eave_sheet_mm',4.5),p.fetch('include_ridge_cap',true) ? 'Yes' : 'No',p.fetch('ridge_wing_mm',200)],
        ['Square|Raked','Yes|No','','Yes|No',''],'SBG eaves and ridge — gable verge remains boxed', lengths: [2,4])
      return unless v
      result={'eave_style'=>v[0],'include_eaves'=>v[1]=='Yes','eave_sheet_mm'=>v[2],'include_ridge_cap'=>v[3]=='Yes','ridge_wing_mm'=>v[4]}
      if p.fetch('cover_type','Colorbond corrugated')=='Colorbond corrugated'
        cap=MeasurementUnits.inputbox(['Include barge capping','Roof overlap wing (mm)','Overlap down barge face (mm)'],
          [p.fetch('include_barge_cap',true) ? 'Yes' : 'No',p.fetch('barge_wing_mm',160),p.fetch('barge_overlap_mm',30)],['Yes|No','',''],'SBG barge cap — modelling allowances', lengths: [1,2]);return unless cap
        result.merge!('include_barge_cap'=>cap[0]=='Yes','barge_wing_mm'=>cap[1],'barge_overlap_mm'=>cap[2])
      end
      result
    end
  end
end
