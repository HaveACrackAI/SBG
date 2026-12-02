# frozen_string_literal: true
module SolidBuildingGroupBuild
  module OutlineSoffits
    extend self
    def inside?(pt,poly)
      Geom.point_in_polygon_2D(Geom::Point3d.new(*pt,0),poly.map{|p|Geom::Point3d.new(*p,0)},true)
    end
    def build(m,g,p)
      roof=p.fetch('roof_outline_mm');walls=p.fetch('soffit_wall_polygons_mm')
      axes=2.times.map do |axis|
        lo,hi=roof.map{|pt|pt[axis]}.minmax
        cuts=([roof]+walls).flat_map{|poly|poly.map{|pt|pt[axis].round(3)}}.select{|v|v>=lo-0.001 && v<=hi+0.001}.uniq.sort
        # Individually measurable panels, no larger than 2400 x 600 in plan.
        limit=axis==0 ? 2400.0 : 600.0
        cuts.each_cons(2).flat_map{|a,b|n=[((b-a)/limit).ceil,1].max;(0...n).map{|i|a+(b-a)*i/n}}+[cuts.last]
      end
      c=Math.cos(p['pitch'].degrees);t=Math.tan(p['pitch'].degrees)*p['slope_sign']
      buildup=p['skin']+p['blanket_installed_mm']+p['batten_depth']+p['rafter_depth']
      height=lambda{|pt|p['roof_reference_z_mm']+t*(pt[p['slope_axis']]-p['roof_reference_coordinate_mm'])-buildup/c}
      mat=Catalogue.material(m,'SB Eaves FC lining — painted white',[235,235,230]);thick=p.fetch('eave_sheet_mm',4.5)
      count=0;area=0.0;quad_count=0
      axes[0].each_cons(2) do |x0,x1|
        axes[1].each_cons(2) do |y0,y1|
          mid=[(x0+x1)/2,(y0+y1)/2]
          next unless inside?(mid,roof) && walls.none?{|wall|inside?(mid,wall)}
          poly=[[x0,y0],[x1,y0],[x1,y1],[x0,y1]]
          EavesRidge.sheet(g,'SBG raked external soffit FC panel',poly.map{|pt|pt+[height.call(pt)]},thick,mat,'SB_ROOF_EAVES')
          count+=1;area+=(x1-x0)*(y1-y0)/c
          poly.each_with_index do |a,i|
            b=poly[(i+1)%4];dx=b[0]-a[0];dy=b[1]-a[1];len=Math.hypot(dx,dy)
            outward=[dy/len,-dx/len];test=[(a[0]+b[0])/2+outward[0]*0.1,(a[1]+b[1])/2+outward[1]*0.1]
            next unless walls.any?{|wall|inside?(test,wall)}
            EavesQuad.run(m,g,p,[a+[height.call(a)-thick/c],b+[height.call(b)-thick/c]],outward.map{|v|-v})
            quad_count+=1
          end
        end
      end
      {panels:count,area_m2:area/1_000_000,quad_runs:quad_count}
    end
  end
end
