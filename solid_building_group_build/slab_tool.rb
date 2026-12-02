# frozen_string_literal: true
require_relative 'measurement_units'
require_relative 'tag_standard'
require_relative 'floor_library'
module SolidBuildingGroupBuild
  module SlabTool
    extend self
    D='solid_building_group_build'
    TYPES=['Waffle pod slab','Stiffened raft slab','Slab on ground','Infill slab'].freeze
    REFERENCE={'type'=>TYPES.first,'topping_mm'=>100.0,'depth_mm'=>400.0,
      'pod_mm'=>1090.0,'rib_mm'=>110.0,'edge_mm'=>400.0,
      'rebate_width_mm'=>160.0,'rebate_drop_mm'=>172.0}.freeze

    def rectangle(wall)
      raise ArgumentError,'Exit group editing first.' if Sketchup.active_model.active_path
      raise ArgumentError,'This first slab version needs an unmoved rectangular wall run.' unless Generators.wall_container_axes_valid?(wall)
      path=SegmentWalls.path(wall,:outer)
      raise ArgumentError,'Select a closed four-sided rectangular wall run.' unless path.size==5 && path.first.distance(path.last).to_mm<0.01
      coords=path[0...-1].map{|p|p.to_a.map(&:to_mm)}
      xs=coords.map(&:first).minmax;ys=coords.map{|p|p[1]}.minmax
      raise ArgumentError,'Rotated, stepped and irregular footprints are not supported yet.' unless coords.all?{|x,y,z|xs.any?{|v|(x-v).abs<0.01} && ys.any?{|v|(y-v).abs<0.01} && (z-coords.first[2]).abs<0.01}
      [xs[0],ys[0],xs[1],ys[1],coords.first[2]]
    end

    def inset(rect,n)
      [rect[0]+n,rect[1]+n,rect[2]-n,rect[3]-n]
    end

    def prism(parent,name,tag,rect,bottom,top,material,hole:nil)
      return if top-bottom<0.01 || rect[2]-rect[0]<0.01 || rect[3]-rect[1]<0.01
      g=parent.entities.add_group;g.name=name
      m=Sketchup.active_model;g.layer=m.layers[tag] || m.layers.add(tag)
      points=->(r){[[r[0],r[1],bottom],[r[2],r[1],bottom],[r[2],r[3],bottom],[r[0],r[3],bottom]].map{|p|p.map(&:mm)}}
      face=g.entities.add_face(points.call(rect))
      if hole
        inner=g.entities.add_face(points.call(hole));g.entities.erase_entities(inner)
        face=g.entities.grep(Sketchup::Face).first
      end
      face.reverse! if face.normal.z<0
      face.pushpull((top-bottom).mm)
      g.entities.grep(Sketchup::Face).each{|f|f.material=material;f.back_material=material}
      g.set_attribute(D,'role',tag.sub('SB_','').downcase)
      raise ArgumentError,"Invalid solid: #{name}" unless g.manifold?
      g
    end

    def intervals(a,b,clear,rib)
      result=[];position=a
      while position<b-0.01
        finish=[position+clear,b].min;result<<[position,finish,false];position=finish
        break if position>=b-0.01
        finish=[position+rib,b].min;result<<[position,finish,true];position=finish
      end
      result
    end

    def build(model,wall,spec=REFERENCE)
      return build_plain(model,wall,spec) if spec['type']=='Slab on ground'
      return build_polygon(model,wall,spec) if spec['outline_mm']
      if !spec['footprint_mm'] && wall
        raise ArgumentError,'Exit group editing and use an untransformed wall boundary.' if model.active_path || !Generators.wall_container_axes_valid?(wall)
        path=SegmentWalls.path(wall,:outer)
        raise ArgumentError,'Slab wall boundary must be closed and level.' unless path.size>=4 && path.first.distance(path.last).to_mm<0.01 && path.all?{|v|(v.z-path.first.z).to_mm.abs<0.01}
        p=FloorOutline.validate(path[0...-1].map{|v|[v.x.to_mm,v.y.to_mm]})
        r=FloorOutline.bounds(p)
        rectangular=p.size==4 && p.all?{|x,y|[r[0],r[2]].include?(x) && [r[1],r[3]].include?(y)}
        return build_polygon(model,wall,spec.merge('outline_mm'=>p,'top_mm'=>path.first.z.to_mm)) unless rectangular
      end
      spec=REFERENCE.merge(spec)
      footprint=spec['footprint_mm'] || rectangle(wall)
      rect=footprint.dup;z=rect.pop
      spec['footprint_mm']=footprint
      raise ArgumentError,'Unknown slab type.' unless TYPES.include?(spec['type'])
      keys=%w[topping_mm depth_mm pod_mm rib_mm edge_mm rebate_width_mm rebate_drop_mm]
      keys.each{|k|spec[k]=Float(spec[k]);raise ArgumentError,"Invalid #{k}" unless spec[k].finite? && spec[k]>=0}
      t=spec['topping_mm'];depth=spec['depth_mm'];edge=spec['edge_mm'];rw=spec['rebate_width_mm'];drop=spec['rebate_drop_mm']
      raise ArgumentError,'Check topping, ribs, edge beam and rebate dimensions.' unless t>0 && depth>t && spec['pod_mm']>0 && spec['rib_mm']>0 && edge>rw && drop<depth && ((rw==0 && drop==0) || (rw>0 && drop>=t))
      raise ArgumentError,'Footprint is too small for these edge beams.' unless rect[2]-rect[0]>2*edge && rect[3]-rect[1]>2*edge
      estimated_cells=((rect[2]-rect[0]-2*edge)/(spec['pod_mm']+spec['rib_mm'])*2+2).ceil*((rect[3]-rect[1]-2*edge)/(spec['pod_mm']+spec['rib_mm'])*2+2).ceil
      raise ArgumentError,'This layout would create too many cells. Increase the spacing or split the slab.' if estimated_cells>5000 && spec['type']!='Infill slab'
      g=model.entities.add_group;g.name="SB #{spec['type']} — #{depth.round}mm overall"
      TagStandard.container(g)
      concrete=Catalogue.material(model,'SB Slab concrete',[174,174,168])
      foam=Catalogue.material(model,'SB EPS waffle pods',[230,232,234])
      return build_edges(g,wall,spec,rect,z,concrete,foam) if spec['edge_rebates'] || spec.key?('local_edge_rebates')
      if spec['type']=='Infill slab'
        ft=Float(spec.fetch('footing_thickness_mm',200));fw=Float(spec.fetch('foundation_width_mm',230))
        raise ArgumentError,'Check infill footing and foundation-wall dimensions.' unless ft.finite? && fw.finite? && ft>0 && ft<depth-[drop,t].max && fw>rw && fw<=edge
        spec.merge!('footing_thickness_mm'=>ft,'foundation_width_mm'=>fw)
        masonry=Catalogue.material(model,'SB Infill foundation masonry',[150,105,80])
        fill=Catalogue.material(model,'SB Prepared infill',[170,148,110])
        prism(g,'Infill concrete floor','SB_SLAB_TOPPING',inset(rect,rw),z-t,z,concrete)
        prism(g,'Separate strip footing','SB_SLAB_STRIP_FOOTINGS',rect,z-depth,z-depth+ft,concrete,hole:inset(rect,edge))
        prism(g,'Foundation masonry','SB_SLAB_FOUNDATION_WALLS',rect,z-depth+ft,z-[drop,t].max,masonry,hole:inset(rect,fw))
        if drop>t
          prism(g,'Foundation inner leaf above rebate','SB_SLAB_FOUNDATION_WALLS',inset(rect,rw),z-drop,z-t,masonry,hole:inset(rect,fw))
        end
        prism(g,'Prepared fill zone','SB_SLAB_FILL',inset(rect,fw),z-depth+ft,z-t,fill)
        return identify(g,wall,spec)
      end
      inner=inset(rect,edge);top_rect=inset(rect,rw)
      prism(g,'Concrete topping','SB_SLAB_TOPPING',top_rect,z-t,z,concrete)
      if rw>0
        prism(g,'Rebated perimeter beam lower','SB_SLAB_EDGE_BEAMS',rect,z-depth,z-drop,concrete,hole:inner)
        prism(g,'Perimeter beam upper','SB_SLAB_EDGE_BEAMS',top_rect,z-drop,z-t,concrete,hole:inner)
      else
        prism(g,'Perimeter beam','SB_SLAB_EDGE_BEAMS',rect,z-depth,z-t,concrete,hole:inner)
      end
      xs=intervals(inner[0],inner[2],spec['pod_mm'],spec['rib_mm'])
      ys=intervals(inner[1],inner[3],spec['pod_mm'],spec['rib_mm'])
      xs.each_with_index do |(a,b,xrib),i|
        ys.each_with_index do |(c,d,yrib),j|
          if xrib || yrib
            prism(g,"Concrete rib #{i+1}-#{j+1}",'SB_SLAB_RIBS',[a,c,b,d],z-depth,z-t,concrete)
          elsif spec['type']==TYPES.first
            prism(g,"EPS pod #{i+1}-#{j+1}",'SB_SLAB_PODS',[a,c,b,d],z-depth,z-t,foam)
          end
        end
      end
      identify(g,wall,spec)
    end

    def concrete_quantity(group)
      tags=%w[SB_SLAB_TOPPING SB_SLAB_RIBS SB_SLAB_EDGE_BEAMS SB_SLAB_STRIP_FOOTINGS]
      total=0.0
      visit=proc do |parent,concrete=false|
        parent.entities.grep(Sketchup::Group).each do |part|
          selected=concrete || tags.include?(part.layer.name)
          if part.entities.grep(Sketchup::Face).any?
            next unless selected
            raise ArgumentError,'Concrete quantity requires closed slab solids.' unless part.manifold?
            total+=part.volume.to_f.abs*0.0254**3
          else
            visit.call(part,selected)
          end
        end
      end
      visit.call(group)
      total
    end

    def identify(g,wall,spec)
      {'kind'=>'slab','slab_spec_json'=>spec.to_json,'host_wall_pid'=>wall && wall.persistent_id,
        'design_status'=>'Modelling reference only; site-specific engineering required',
        'reinforcement_modelled'=>false,'wet_area_recesses'=>false,
        'reference_detail'=>spec['type']==TYPES.first ? 'Cordeaux CC/7/10 details 1-2; regular test grid, not project beam layout' : 'Generic modelling arrangement; not a project-engineered layout'}.each{|k,v|g.set_attribute(D,k,v)}
      if spec['type']==TYPES.first
        g.set_attribute(D,'concrete_volume_m3',concrete_quantity(g))
        g.set_attribute(D,'concrete_quantity_basis','Generated concrete solids only; excludes EPS pods; no waste allowance')
      end
      FloorLibrary.apply_materials(Sketchup.active_model,g,spec)
      BuildingContext.stamp(g,spec.slice('unit_id','level_id')) if defined?(BuildingContext)
      g
    end

    EDGE_NAMES=['South (Y min)','East (X max)','North (Y max)','West (X min)'].freeze
    def edge_name(spec,index)
      spec['outline_mm'] ? "Edge #{index+1}" : EDGE_NAMES.fetch(index)
    end
    def edge_values(spec)
      count=spec['outline_mm'] ? spec['outline_mm'].size : 4
      (0...count).map{|i|(spec.fetch('edge_rebates',{})[i.to_s] || {'width_mm'=>spec['rebate_width_mm'],'drop_mm'=>spec['rebate_drop_mm']}).dup}
    end

    def build_edges(g,wall,spec,r,z,concrete,foam)
      edges=edge_values(spec);depth=spec['depth_mm'];t=spec['topping_mm']
      infill=spec['type']=='Infill slab';band=infill ? Float(spec.fetch('foundation_width_mm',230)) : spec['edge_mm']
      ft=Float(spec.fetch('footing_thickness_mm',200))
      raise ArgumentError,'Invalid foundation width.' unless band.finite? && band>0 && band<=spec['edge_mm']
      edges.each do |e|
        w=Float(e['width_mm']);d=Float(e['drop_mm']);e.merge!('width_mm'=>w,'drop_mm'=>d)
        raise ArgumentError,'Rebate must fit inside the perimeter beam/wall and above its base.' unless w.finite? && d.finite? && ((w==0 && d==0) || (w>0 && w<band && d>0 && d<depth))
        raise ArgumentError,'Rebate intersects the infill footing.' if infill && (!ft.finite? || ft<=0 || ft>=depth-[d,t].max)
      end
      spec['edge_rebates']=edges.each_with_index.to_h{|e,i|[i.to_s,e]}
      locals=local_rebate_values(spec,r,band,depth,t,infill,ft)
      spec['local_edge_rebates']=locals if spec.key?('local_edge_rebates')
      inner=inset(r,band)
      xs=[r[0],inner[0],r[0]+edges[3]['width_mm'],r[2]-edges[1]['width_mm'],inner[2],r[2]].uniq.sort
      ys=[r[1],inner[1],r[1]+edges[0]['width_mm'],r[3]-edges[2]['width_mm'],inner[3],r[3]].uniq.sort
      locals.each do |local|
        box=local_rebate_rect(r,local)
        xs.concat([box[0],box[2]]);ys.concat([box[1],box[3]])
      end
      xs=xs.uniq.sort;ys=ys.uniq.sort
      raise ArgumentError,'Too many local rebate subdivisions; simplify the segments.' if (xs.length-1)*(ys.length-1)>10000
      masonry=Catalogue.material(Sketchup.active_model,'SB Infill foundation masonry',[150,105,80]) if infill
      if infill
        prism(g,'Separate strip footing','SB_SLAB_STRIP_FOOTINGS',r,z-depth,z-depth+ft,concrete,hole:inset(r,spec['edge_mm']))
        fill=Catalogue.material(Sketchup.active_model,'SB Prepared infill',[170,148,110])
        prism(g,'Prepared fill','SB_SLAB_FILL',inner,z-depth+ft,z-t,fill)
      end
      xs.each_cons(2) do |a,b|
        ys.each_cons(2) do |c,d|
          x=(a+b)/2;y=(c+d)/2
          next if x>inner[0] && x<inner[2] && y>inner[1] && y<inner[3]
          distances=[y-r[1],r[2]-x,r[3]-y,x-r[0]]
          drops=edges.each_with_index.filter_map do |e,i|
            offset=edge_offset(r,i,x,y)
            local=locals.find{|s|s['edge_index']==i && offset>=s['start_mm'] && offset<s['end_mm']}
            effective=local || e
            effective['drop_mm'] if distances[i]<effective['width_mm']
          end
          drop=drops.max || 0;cell=[a,c,b,d]
          if infill
            prism(g,'Foundation masonry edge','SB_SLAB_FOUNDATION_WALLS',cell,z-depth+ft,z-[drop,t].max,masonry)
            prism(g,'Concrete edge topping','SB_SLAB_TOPPING',cell,z-t,z-drop,concrete) if drop<t
          else
            prism(g,'Perimeter edge concrete','SB_SLAB_EDGE_BEAMS',cell,z-depth,z-drop,concrete)
          end
        end
      end
      prism(g,'Concrete topping','SB_SLAB_TOPPING',inner,z-t,z,concrete)
      unless infill
        intervals(inner[0],inner[2],spec['pod_mm'],spec['rib_mm']).each do |a,b,xrib|
          intervals(inner[1],inner[3],spec['pod_mm'],spec['rib_mm']).each do |c,d,yrib|
            if xrib || yrib
              prism(g,'Concrete rib','SB_SLAB_RIBS',[a,c,b,d],z-depth,z-t,concrete)
            elsif spec['type']==TYPES.first
              prism(g,'EPS pod','SB_SLAB_PODS',[a,c,b,d],z-depth,z-t,foam)
            end
          end
        end
      end
      identify(g,wall,spec)
    end

    def edit_edge(old,index)
      previous=JSON.parse(old.get_attribute(D,'slab_spec_json'));e=edge_values(previous)[index]
      action=UI.inputbox(['Edge rebate'],[e['width_mm'].to_f==0 ? 'No rebate' : 'Rebate'],['Rebate|No rebate'],"SBG #{edge_name(previous,index)}")
      return unless action
      values=action.first=='No rebate' ? [0,0] : MeasurementUnits.inputbox(['Width (mm)','Drop (mm)'],[e['width_mm'].to_f>0 ? e['width_mm'] : 160,e['drop_mm'].to_f>0 ? e['drop_mm'] : 172],"SBG #{edge_name(previous,index)} rebate", lengths: [0,1])
      return unless values
      edges=edge_values(previous).each_with_index.to_h{|v,i|[i.to_s,v]}
      edges[index.to_s]={'width_mm'=>Float(values[0]),'drop_mm'=>Float(values[1])}
      model=Sketchup.active_model
      UI.start_timer(0.1,false) do
        if Sketchup.active_model==model && old.valid?
          SolidBuildingGroupBuild.with_operation('SBG edit one slab rebate'){|m|replace(m,old,{'edge_rebates'=>edges})}
        end
      end
    rescue ArgumentError=>e
      UI.messagebox(e.message)
    end

    class EdgePicker
      def initialize(slab);@slab=slab;@pending=false;end
      def activate;Sketchup.status_text='SBG rebate: point near an outer slab edge; blue line shows the edge. Click to edit. Esc cancels.';end
      def onMouseMove(_flags,x,y,view)
        return unless @slab.valid?
        spec=JSON.parse(@slab.get_attribute(SlabTool::D,'slab_spec_json'))
        count=spec['outline_mm'] ? spec['outline_mm'].size : 4
        corners=(0...count).map{|i|SlabTool.local_edge_line(@slab,i).first}
        point=Geom.intersect_line_plane(view.pickray(x,y),[corners.first,Z_AXIS])
        return unless point
        @index=(0...count).min_by{|i|a=corners[i];c=corners[(i+1)%count];v=c-a;q=[[((point-a).dot(v)/v.dot(v)),0].max,1].min;point.distance(Geom.linear_combination(1-q,a,q,c))}
        @line=[corners[@index],corners[(@index+1)%count]];view.invalidate
      end
      def draw(view)
        return unless @line
        view.drawing_color='blue';view.line_width=5;view.draw(GL_LINES,@line)
        view.draw_text(view.screen_coords(@line.first),"Edge #{@index+1}")
      end
      def onLButtonDown(flags,x,y,view)
        return if @pending
        onMouseMove(flags,x,y,view);return unless @index
        @pending=true;model=Sketchup.active_model;index=@index;slab=@slab
        UI.start_timer(0.1,false){if Sketchup.active_model==model && slab.valid?;model.select_tool(nil);SlabTool.edit_edge(slab,index);end}
      end
      def onCancel(_reason,view);Sketchup.active_model.select_tool(nil);view.invalidate;end
    end

    def replace(model,old,spec)
      raise ArgumentError,'Exit group editing before editing a slab.' if model.active_path
      raise ArgumentError,'Moved/scaled slabs require reattachment before editing.' unless old.transformation.identity?
      wall=model.entities.grep(Sketchup::Group).find{|g|g.persistent_id==old.get_attribute(D,'host_wall_pid')}
      raise ArgumentError,'The slab host wall was not found; no changes made.' unless wall || JSON.parse(old.get_attribute(D,'slab_spec_json'))['outline_mm']
      raise ArgumentError,'Existing recesses need migration before this edit.' if old.get_attribute(D,'wet_area_recesses',false)
      previous=JSON.parse(old.get_attribute(D,'slab_spec_json'))
      spec=previous.merge(spec)
      spec['footprint_mm']=previous['footprint_mm'] || [old.bounds.min.x.to_mm,old.bounds.min.y.to_mm,old.bounds.max.x.to_mm,old.bounds.max.y.to_mm,old.bounds.max.z.to_mm]
      replacement=build(model,wall,spec)
      replacement.layer=old.layer;replacement.name=old.name;replacement.hidden=old.hidden?
      if wall && spec['rebate_drop_mm'].to_f!=previous['rebate_drop_mm'].to_f
        lower_brick_finish(model,wall,spec['rebate_drop_mm'].to_f)
      end
      model.selection.clear
      model.entities.erase_entities(old)
      model.selection.add(replacement)
      replacement
    end

    def edit(old)
      action=UI.inputbox(['Edit'],['Construction and dimensions'],['Construction and dimensions|Edge rebates|Local edge rebate|Edit footprint'],'SBG Edit slab')
      return unless action
      if action.first=='Edit footprint'
        require_relative 'floor_footprint_edit'
        return FloorFootprintEdit.start(old)
      end
      if action.first=='Local edge rebate'
        Sketchup.active_model.select_tool(LocalEdgePicker.new(old))
        return
      end
      if action.first=='Edge rebates'
        Sketchup.active_model.select_tool(EdgePicker.new(old))
        return
      end
      previous=JSON.parse(old.get_attribute(D,'slab_spec_json'))
      chosen=UI.inputbox(['Slab construction'],[previous['type']],[TYPES.join('|')],'SBG Edit slab');return unless chosen
      configured_defaults=REFERENCE.merge(previous).merge('type'=>chosen.first)
      if chosen.first=='Slab on ground'
        configured_defaults.merge!('topping_mm'=>previous['topping_mm'],'depth_mm'=>previous['topping_mm'])
      elsif previous['type']=='Slab on ground'
        configured_defaults=previous.merge(REFERENCE).merge('type'=>chosen.first)
      end
      if chosen.first=='Stiffened raft slab' && previous['type']=='Waffle pod slab'
        configured_defaults.merge!('pod_mm'=>3000.0,'rib_mm'=>400.0)
        configured_defaults.delete('pod_height_mm')
      end
      configured_defaults.merge!('footing_thickness_mm'=>previous.fetch('footing_thickness_mm',200.0),'foundation_width_mm'=>previous.fetch('foundation_width_mm',230.0)) if chosen.first=='Infill slab'
      return FloorLibrary.show(kind: :slab,spec:configured_defaults) do |configured|
        raise ArgumentError,'The selected slab is no longer available.' unless old.valid?
        SolidBuildingGroupBuild.with_operation('SBG edit slab'){|model|replace(model,old,configured)}
      end
    rescue ArgumentError=>e
      UI.messagebox(e.message)
    end

    def lower_brick_finish(model,wall,drop)
      records=SegmentWalls.records(wall)
      (0...Generators.wall_points(wall).length-1).each do |i|
        p=SegmentWalls.parameters(wall,i).dup
        raise ArgumentError,'This first rebate integration requires brick veneer on every perimeter wall.' unless p['brick_sill_rule']
        p['external_finish_down_mm']=drop;records[i.to_s]=p
      end
      wall.set_attribute(D,'segment_parameters_json',records.to_json)
      Generators.rebuild_wall(model,wall)
    end

    def start(type)
      model=Sketchup.active_model;wall=model.selection.grep(Sketchup::Group).find{|g|g.get_attribute(D,'kind')=='wall'}
      unless wall
        model.select_tool(ToolPalette::Picker.new('SBG slab: click the enclosing rectangular wall run. Esc cancels.'){|path|
          w=path.find{|e|e.is_a?(Sketchup::Group)&&e.get_attribute(D,'kind')=='wall'}
          if w;model.select_tool(nil);model.selection.clear;model.selection.add(w);start(type);end
        });return
      end
      if model.entities.grep(Sketchup::Group).any?{|g|g.get_attribute(D,'kind')=='slab' && g.get_attribute(D,'host_wall_pid')==wall.persistent_id}
        UI.messagebox('This wall run already has an SBG slab. Duplicate creation cancelled.');return
      end
      waffle=type==TYPES.first
      brick=(0...Generators.wall_points(wall).length-1).map{|i|!!SegmentWalls.parameters(wall,i)['brick_sill_rule']}
      raise ArgumentError,'Mixed brick/cladding perimeter rebates need a separate detail; this version supports uniform perimeter construction.' if brick.uniq.size>1
      values=MeasurementUnits.inputbox(['Topping (mm)','Overall depth (mm)','Edge beam width (mm)',waffle ? 'Pod width (mm)' : 'Clear spacing between beams (mm)',waffle ? 'Rib width (mm)' : 'Internal beam width (mm)','Brick rebate width (mm; 0 for none)','Brick rebate drop (mm; 0 for none)'],[100,400,400,waffle ? 1090 : 3000,waffle ? 110 : 400,brick.first ? 160 : 0,brick.first ? 172 : 0],"SBG #{type} — modelling dimensions, engineer to verify", lengths: [0,1,2,3,4,5,6])
      return unless values
      spec=Hash[%w[topping_mm depth_mm edge_mm pod_mm rib_mm rebate_width_mm rebate_drop_mm].zip(values)].merge('type'=>type)
      SolidBuildingGroupBuild.with_operation('SBG create slab') do |m|
        m.selection.clear;g=build(m,wall,spec)
        lower_brick_finish(m,wall,Float(spec['rebate_drop_mm'])) if Float(spec['rebate_drop_mm'])>0
        m.selection.add(g)
      end
    end
  end
end

require_relative 'slab_local_rebates'
require_relative 'slab_polygon'
