# frozen_string_literal: true
require_relative 'floor_outline'
module SolidBuildingGroupBuild
  module SlabTool
    def build_plain(model,wall,spec)
      s=REFERENCE.merge(spec)
      thickness=Float(s.fetch('topping_mm'))
      raise ArgumentError,'Slab thickness must be positive and finite.' unless thickness.finite? && thickness>0
      if s['outline_mm']
        outline=FloorOutline.validate(s['outline_mm']);top=Float(s.fetch('top_mm'))
      else
        rectangle=s['footprint_mm'] || self.rectangle(wall)
        x1,y1,x2,y2,top=rectangle
        outline=FloorOutline.validate([[x1,y1],[x2,y1],[x2,y2],[x1,y2]])
        top=Float(top)
      end
      raise ArgumentError,'Slab top must be finite.' unless top.finite?
      s.merge!('outline_mm'=>outline,'top_mm'=>top,'depth_mm'=>thickness,'edge_mm'=>0.0,'rib_mm'=>0.0,'rebate_width_mm'=>0.0,'rebate_drop_mm'=>0.0,'edge_rebates'=>{},'edge_band_widths'=>{},'local_edge_rebates'=>[])
      g=model.entities.add_group;g.name="SB Slab on ground — #{thickness.round}mm"
      TagStandard.container(g)
      concrete=Catalogue.material(model,'SB Slab concrete',[174,174,168])
      FloorOutline.solid(g,'Concrete slab','SB_SLAB_TOPPING',FloorOutline.triangles(outline),top-thickness,top,concrete)
      identify(g,wall,s)
    rescue Exception
      g.erase! if g && g.valid?
      raise
    end

    def build_polygon(model,wall,spec)
      s=REFERENCE.merge(spec);p=FloorOutline.validate(s.fetch('outline_mm'));z=Float(s.fetch('top_mm'))
      raise ArgumentError,'Invalid slab level or type.' unless z.finite? && TYPES.include?(s['type'])
      %w[topping_mm depth_mm pod_mm rib_mm edge_mm rebate_width_mm rebate_drop_mm].each{|k|s[k]=Float(s[k]);raise ArgumentError,"Invalid #{k}" unless s[k].finite? && s[k]>=0}
      t=s['topping_mm'];depth=s['depth_mm'];edge=s['edge_mm'];infill=s['type']==TYPES.last
      raise ArgumentError,'Invalid slab thickness, pod spacing or beam width.' unless depth>t && t>0 && edge>0 && s['pod_mm']>0 && s['rib_mm']>0
      band=infill ? Float(s.fetch('foundation_width_mm',230)) : edge;ft=Float(s.fetch('footing_thickness_mm',200))
      raise ArgumentError,'Invalid foundation dimensions.' unless band.finite? && band>0 && band<=edge && (!infill || (ft.finite? && ft>0 && ft<depth-t))
      band_data=s.fetch('edge_band_widths',{})
      raise ArgumentError,'Invalid edge-band records.' unless band_data.is_a?(Hash) && band_data.keys.all?{|k|k.to_s.match?(/\A\d+\z/) && k.to_i<p.size}
      band_widths=p.each_index.map{|i|Float(band_data.fetch(i.to_s,band))}
      raise ArgumentError,'Perimeter band widths must be between zero and the selected edge-beam width.' unless band_widths.all?{|width|width.finite? && width>=0 && width<=band}
      raise ArgumentError,'Shared-edge suppression is not available for infill slabs.' if infill && band_widths.any?{|width|(width-band).abs>0.001}
      outer=FloorOutline.triangles(p)
      core=if band_widths.all?{|width|(width-band).abs<0.001}
        FloorOutline.triangles(FloorOutline.inset(p,band))
      else
        FloorOutline.subtract(outer,edge_band_cutters(p,band_widths))
      end
      raise ArgumentError,'The reviewed slab areas leave no usable slab core.' if core.empty?
      perimeter=FloorOutline.subtract(outer,core)
      edge_data=s.fetch('edge_rebates',{})
      raise ArgumentError,'Invalid edge-rebate records.' unless edge_data.is_a?(Hash) && edge_data.keys.all?{|k|k.to_s.match?(/\A\d+\z/) && k.to_i<p.size}
      edges=p.each_index.map{|i|edge_data.fetch(i.to_s,{'width_mm'=>s['rebate_width_mm'],'drop_mm'=>s['rebate_drop_mm']}).dup}
      edges.each do |e|
        w=Float(e.fetch('width_mm'));d=Float(e.fetch('drop_mm'));e.merge!('width_mm'=>w,'drop_mm'=>d)
        raise ArgumentError,'Rebate must fit within the perimeter band and above its base.' unless w.finite? && d.finite? && ((w==0 && d==0) || (w>0 && w<band && d>0 && d<depth))
        raise ArgumentError,'Rebate intersects the strip footing.' if infill && ft>=depth-[d,t].max
      end
      lengths=p.each_index.map{|i|a=p[i];b=p[(i+1)%p.size];Math.hypot(b[0]-a[0],b[1]-a[1])}
      locals=local_rebate_values(s,FloorOutline.bounds(p),band,depth,t,infill,ft,lengths)
      s.merge!('outline_mm'=>p,'top_mm'=>z,'edge_rebates'=>edges.each_with_index.to_h{|e,i|[i.to_s,e]},
        'edge_band_widths'=>band_widths.each_with_index.to_h{|width,i|[i.to_s,width]},'local_edge_rebates'=>locals)
      regions=[]
      p.each_index do |i|
        a=p[i];b=p[(i+1)%p.size];len=lengths[i];u=[(b[0]-a[0])/len,(b[1]-a[1])/len];n=[-u[1],u[0]]
        cuts=[0.0,len]+locals.select{|v|v['edge_index']==i}.flat_map{|v|v.values_at('start_mm','end_mm')}
        cuts.uniq.sort.each_cons(2) do |lo,hi|
          setting=locals.find{|v|v['edge_index']==i && (lo+hi)/2>=v['start_mm'] && (lo+hi)/2<v['end_mm']} || edges[i]
          w=setting['width_mm'];next if w==0
          regions<<[setting['drop_mm'],edge_strip_parts(p,i,lo,hi,w)]
        end
      end
      g=model.entities.add_group;g.name="SB #{s['type']} — shaped footprint";g.layer=model.layers['SB_SLABS'] || model.layers.add('SB_SLABS')
      concrete=Catalogue.material(model,'SB Slab concrete',[174,174,168]);foam=Catalogue.material(model,'SB EPS waffle pods',[230,232,234])
      masonry=Catalogue.material(model,'SB Infill foundation masonry',[150,105,80]) if infill
      remaining=perimeter
      regions.sort_by{|d,_|-d}.each do |drop,cutters|
        parts=FloorOutline.clip(remaining,cutters);remaining=FloorOutline.subtract(remaining,cutters)
        polygon_edge_solid(g,parts,z,depth,t,drop,infill,ft,concrete,masonry)
      end
      polygon_edge_solid(g,remaining,z,depth,t,0,infill,ft,concrete,masonry)
      FloorOutline.solid(g,'Concrete topping','SB_SLAB_TOPPING',core,z-t,z,concrete)
      if infill
        footing_core=FloorOutline.triangles(FloorOutline.inset(p,edge))
        FloorOutline.solid(g,'Separate strip footing','SB_SLAB_STRIP_FOOTINGS',FloorOutline.subtract(outer,footing_core),z-depth,z-depth+ft,concrete)
        fill=Catalogue.material(model,'SB Prepared infill',[170,148,110])
        FloorOutline.solid(g,'Prepared fill','SB_SLAB_FILL',core,z-depth+ft,z-t,fill)
      else
        r=FloorOutline.bounds(p);xs=intervals(r[0]+edge,r[2]-edge,s['pod_mm'],s['rib_mm']);ys=intervals(r[1]+edge,r[3]-edge,s['pod_mm'],s['rib_mm'])
        raise ArgumentError,'Too many pod cells; increase spacing.' if xs.size*ys.size>5000
        xs.each_with_index do |(a,b,xrib),i|
          ys.each_with_index do |(c,d,yrib),j|
            parts=FloorOutline.clip(core,[FloorOutline.rect([a,c,b,d])]);next if parts.empty?
            if xrib || yrib
              FloorOutline.solid(g,"Concrete rib #{i}-#{j}",'SB_SLAB_RIBS',parts,z-depth,z-t,concrete)
            elsif s['type']==TYPES.first
              FloorOutline.solid(g,"EPS pod #{i}-#{j}",'SB_SLAB_PODS',parts,z-depth,z-t,foam)
            end
          end
        end
      end
      identify(g,wall,s)
    rescue Exception
      g.erase! if g && g.valid?
      raise
    end

    def edge_band_cutters(polygon,widths)
      polygon.each_index.flat_map do |i|
        width=widths[i]
        next [] if width<=0.001
        a=polygon[i];b=polygon[(i+1)%polygon.length]
        dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy)
        raise ArgumentError,'A slab edge has no usable length.' if length<0.01
        ux=dx/length;uy=dy/length;nx=-uy;ny=ux
        extension=width*2.0+1.0
        start=[a[0]-ux*extension,a[1]-uy*extension]
        finish=[b[0]+ux*extension,b[1]+uy*extension]
        strip=[start,finish,[finish[0]+nx*width,finish[1]+ny*width],[start[0]+nx*width,start[1]+ny*width]]
        FloorOutline.triangles(FloorOutline.validate(strip))
      end
    end

    def edge_strip_parts(polygon,index,from,to,width)
      a=polygon[index];b=polygon[(index+1)%polygon.length]
      dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy)
      ux=dx/length;uy=dy/length;nx=-uy;ny=ux
      start_extension=from<=0.001 ? width*2.0+1.0 : 0.0
      finish_extension=to>=length-0.001 ? width*2.0+1.0 : 0.0
      start=[a[0]+ux*(from-start_extension),a[1]+uy*(from-start_extension)]
      finish=[a[0]+ux*(to+finish_extension),a[1]+uy*(to+finish_extension)]
      strip=[start,finish,[finish[0]+nx*width,finish[1]+ny*width],[start[0]+nx*width,start[1]+ny*width]]
      FloorOutline.clip(FloorOutline.triangles(polygon),FloorOutline.triangles(FloorOutline.validate(strip)))
    end
    def polygon_edge_solid(g,parts,z,depth,t,drop,infill,ft,concrete,masonry)
      if infill
        FloorOutline.solid(g,'Foundation masonry edge','SB_SLAB_FOUNDATION_WALLS',parts,z-depth+ft,z-[drop,t].max,masonry)
        FloorOutline.solid(g,'Concrete edge topping','SB_SLAB_TOPPING',parts,z-t,z-drop,concrete) if drop<t
      else
        FloorOutline.solid(g,'Perimeter concrete','SB_SLAB_EDGE_BEAMS',parts,z-depth,z-drop,concrete)
      end
    end
  end
end
