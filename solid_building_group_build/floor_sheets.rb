# frozen_string_literal: true
require_relative 'tag_standard'
module SolidBuildingGroupBuild
  module FloorSheets
    extend self
    D='solid_building_group_build'
    MATERIAL='ee0f23cc-0e8f-4647-b325-d12733ec9e52'

    def stock_dimensions(spec)
      fallback=spec['type']=='Balcony bearer and joist' ? [2700.0,600.0] : [3600.0,900.0]
      return fallback if spec['type']=='Balcony bearer and joist'
      chosen=spec.dig('floor_materials','sheeting')
      record=chosen && LibraryAdapter.texture_record(chosen['id'])
      return fallback unless record && (record.key?('panel_length_mm') || record.key?('panel_width_mm'))
      dimensions=%w[panel_length_mm panel_width_mm].map{|key|Float(record.fetch(key))}
      raise ArgumentError,'Floor sheet stock dimensions must be positive and finite.' unless dimensions.all?{|n|n.finite? && n>0}
      dimensions
    end

    def build(model,floor,spec,rect,top,centres)
      return if spec['sheet_drawn']==false
      chosen=spec.dig('floor_materials','sheeting')
      record=chosen && LibraryAdapter.texture_record(chosen['id'])
      if spec['type']!='Balcony bearer and joist' && FloorConstruction.decking_record?(record)
        outline=spec['outline_mm'] || FloorOutline.rect(rect)
        parts=FloorOutline.triangles(FloorOutline.validate(outline))
        cutters=Array(spec['stair_openings']).flat_map{|hole|FloorOutline.triangles(TimberFloor.opening_outline(hole))}
        parts=FloorOutline.subtract(parts,cutters) unless cutters.empty?
        material=Catalogue.library_material(model,chosen['id'],chosen['name'],[181,142,92])
        parameters=FloorConstruction.decking_parameters(record,spec)
        layout=parameters.merge('board_width_mm'=>parameters['deck_board_width_mm'],'board_length_mm'=>parameters['deck_board_length_mm'])
        parent=FloorLibrary.build_surface(floor,chosen['name'],parts,top,top+spec['sheet'],material,{'material_id'=>chosen['id'],'position'=>'above_structure'},spec,layout:layout)
        parent.hidden=!spec['show_sheet'] if parent
        floor.set_attribute(D,'sheet_layout_summary',{'representation'=>'deck_boards','board_width_mm'=>layout['board_width_mm'],'stock_length_mm'=>layout['board_length_mm'],'gap_mm'=>layout['deck_board_gap_mm'],'thickness_mm'=>spec['sheet']}.to_json)
        return parent
      end
      length,width=stock_dimensions(spec)
      balcony=spec['type']=='Balcony bearer and joist'
      # Sheet long axes run across the joists. End joints land on joist centres.
      y_joists=spec['direction']=='Y'
      a0,a1=y_joists ? [rect[0],rect[2]] : [rect[1],rect[3]]
      b0,b1=y_joists ? [rect[1],rect[3]] : [rect[0],rect[2]]
      raise ArgumentError,'Too many floor sheets for this footprint.' if ((a1-a0)/length+2)*((b1-b0)/width+1)>20_000
      parent=floor.entities.add_group;parent.name='T&G particleboard sheets — 3600x900 stock, 19mm preset'
      TagStandard.container(parent)
      parent.hidden=!spec['show_sheet']
      chosen=spec.fetch('floor_materials',{})['sheeting']
      parent.name="#{chosen['name']} sheets — #{length.round(2)}x#{width.round(2)} stock" if chosen && !balcony
      material_id=chosen ? chosen['id'] : MATERIAL
      material=Catalogue.library_material(model,material_id,chosen ? chosen['name'] : 'SB T&G particleboard sheet',[194,174,132])
      if balcony
        parent.name='FC flooring sheets — 2700x600x19 stock'
        material=Catalogue.material(model,'SB 19mm structural FC balcony flooring',[164,171,166])
      end
      count=0;cut=0;area=0.0;row=0;b=b0;seams=[]
      while b<b1-0.01
        finish_b=[b+width,b1].min;a=a0;first=true
        while a<a1-0.01
          target=a+(first && row.odd? ? length/2 : length)
          if a1<=target+0.01
            finish_a=a1
          else
            finish_a=centres.select{|v|v>a+0.01 && v<=target+0.01}.max
            raise ArgumentError,'No joist supports the sheet end within the stock length.' unless finish_a
            seams<<finish_a
          end
          r=y_joists ? [a,b,finish_a,finish_b] : [b,a,finish_b,finish_a]
          if spec['outline_mm']
            outline_parts ||= FloorOutline.triangles(FloorOutline.validate(spec['outline_mm']))
            base_parts=FloorOutline.clip(outline_parts,[FloorOutline.rect(r)])
            parts=base_parts
            opening_cutters ||= spec.fetch('stair_openings',[]).flat_map{|record|FloorOutline.triangles(TimberFloor.opening_outline(record))}
            parts=FloorOutline.subtract(parts,opening_cutters) unless opening_cutters.empty?
            unless parts.empty?
              count+=1;piece_area=parts.sum{|p|FloorOutline.area(p)}/1_000_000.0;area+=piece_area
              base_area=base_parts.sum{|p|FloorOutline.area(p)}
              clipped=(base_area-(finish_a-a)*(finish_b-b)).abs>0.01 || (base_area-piece_area*1_000_000).abs>0.01
              is_cut=clipped || finish_a-a<length-0.01 || finish_b-b<width-0.01;cut+=1 if is_cut
              piece=FloorOutline.solid(parent,"T&G sheet #{count} — perimeter cut",'SB_FLOOR_SHEETING',parts,top,top+spec['sheet'],material)
              {'kind'=>'floor_sheet','stock_length_mm'=>length,'stock_width_mm'=>width,'thickness_mm'=>spec['sheet'],'material_id'=>material_id,'area_m2'=>piece_area,'is_cut'=>is_cut,'row'=>row+1}.each{|k,v|piece.set_attribute(D,k,v)}
            end
            a=finish_a;first=false;next
          end
          if spec.fetch('stair_openings',[]).any?
            parts=FloorOpenings.subtract(r,spec['stair_openings'].map{|h|h['rect']})
            parts.each do |part|
              count+=1;cut+=1;part_area=(part[2]-part[0])*(part[3]-part[1])/1_000_000.0;area+=part_area
              piece=SlabTool.prism(parent,"T&G sheet #{count} — stair cut",'SB_FLOOR_SHEETING',part,top,top+spec['sheet'],material)
              {'kind'=>'floor_sheet','stock_length_mm'=>length,'stock_width_mm'=>width,'thickness_mm'=>spec['sheet'],'material_id'=>material_id,'area_m2'=>part_area,'is_cut'=>true}.each{|k,v|piece.set_attribute(D,k,v)}
            end
            a=finish_a;first=false;next
          end
          count+=1;l=finish_a-a;w=finish_b-b;is_cut=l<length-0.01 || w<width-0.01;cut+=1 if is_cut
          piece=SlabTool.prism(parent,"T&G sheet #{count} — #{l.round(1)}x#{w.round(1)}x#{spec['sheet']}",'SB_FLOOR_SHEETING',r,top,top+spec['sheet'],material)
          piece.name="FC sheet #{count} — #{l.round(1)}x#{w.round(1)}x#{spec['sheet']}" if balcony
          {'kind'=>'floor_sheet','stock_length_mm'=>length,'stock_width_mm'=>width,'thickness_mm'=>spec['sheet'],
            'cut_length_mm'=>l,'cut_width_mm'=>w,'is_cut'=>is_cut,'row'=>row+1,'area_m2'=>l*w/1_000_000,
            'material_id'=>material_id,'edge_type'=>'T&G long edges; square cut ends','quantity_basis'=>'Installed piece; not an optimised purchase sheet'}.each{|k,v|piece.set_attribute(D,k,v)}
          piece.set_attribute(D,'material_id','structural_fc_19mm_balcony') if balcony
          # Use the unsplit lower sheet in the library's two-row texture atlas,
          # so the artwork does not add false joints inside real sheet geometry.
          face=piece.entities.grep(Sketchup::Face).find{|f|f.normal.z>0.9}
          if material.texture && !chosen
            pts=y_joists ? [[a,b],[a+length,b],[a,b+width]] : [[b,a],[b,a+length],[b+width,a]]
            mapping=pts.zip([[0,0.5],[1,0.5],[0,1]]).flat_map{|p,uv|[Geom::Point3d.new(p[0].mm,p[1].mm,(top+spec['sheet']).mm),Geom::Point3d.new(uv[0],uv[1],0)]}
            face.position_material(material,mapping,true)
          end
          area+=l*w/1_000_000;a=finish_a;first=false
        end
        b=finish_b;row+=1
      end
      floor.set_attribute(D,'sheet_layout_summary',{'pieces'=>count,'cut_pieces'=>cut,'installed_area_m2'=>area,
        'stock_size_mm'=>[length,width],'thickness_mm'=>spec['sheet'],'waste_allowance_included'=>false,
        'end_joints_supported'=>seams.all?{|v|centres.any?{|c|(c-v).abs<0.01}}}.to_json)
      parent
    end
  end
end
