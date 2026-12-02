# frozen_string_literal: true
module SolidBuildingGroupBuild
  # Millimetre-space simple polygons. No external geometry dependencies.
  module FloorOutline
    extend self
    EPS = 0.001
    def cross(a,b,c)
      (b[0]-a[0])*(c[1]-a[1])-(b[1]-a[1])*(c[0]-a[0])
    end
    def area(p)
      p.each_index.sum{|i|a=p[i];b=p[(i+1)%p.size];a[0]*b[1]-b[0]*a[1]}/2.0
    end
    def clean(p)
      q=[];p.each{|v|q<<v unless q.last && Math.hypot(v[0]-q.last[0],v[1]-q.last[1])<EPS}
      q.pop if q.size>1 && Math.hypot(q.first[0]-q.last[0],q.first[1]-q.last[1])<EPS
      loop do
        i=q.each_index.find{|j|cross(q[j-1],q[j],q[(j+1)%q.size]).abs<EPS} if q.size>3
        break unless i
        q.delete_at(i)
      end
      q
    end
    def on_segment?(a,b,p)
      cross(a,b,p).abs<EPS*[Math.hypot(b[0]-a[0],b[1]-a[1]),1].max && p[0].between?([a[0],b[0]].min-EPS,[a[0],b[0]].max+EPS) && p[1].between?([a[1],b[1]].min-EPS,[a[1],b[1]].max+EPS)
    end
    def intersects?(a,b,c,d)
      u=cross(a,b,c);v=cross(a,b,d);w=cross(c,d,a);x=cross(c,d,b)
      (u*v<0 && w*x<0) || on_segment?(a,b,c) || on_segment?(a,b,d) || on_segment?(c,d,a) || on_segment?(c,d,b)
    end
    def validate(raw)
      raise ArgumentError,'Outline must be a closed perimeter with at least three corners.' unless raw.is_a?(Array) && raw.size>=3
      p=raw.map{|v|raise ArgumentError,'Invalid outline point.' unless v.is_a?(Array) && v.size==2;v.map{|n|Float(n)}}
      raise ArgumentError,'Outline coordinates must be finite.' unless p.flatten.all?(&:finite?)
      p.pop if p.first==p.last
      raise ArgumentError,'Outline needs 3 to 100 distinct corners.' unless p.size.between?(3,100)
      p.each_index do |i|
        a=p[i];b=p[(i+1)%p.size]
        raise ArgumentError,'Outline contains a zero-length edge.' if Math.hypot(b[0]-a[0],b[1]-a[1])<0.01
        ((i+1)...p.size).each do |j|
          next if j==i+1 || (i==0 && j==p.size-1)
          raise ArgumentError,'Outline crosses or touches itself.' if intersects?(a,b,p[j],p[(j+1)%p.size])
        end
      end
      raise ArgumentError,'Outline has no usable area.' if area(p).abs<1
      # Canonical origin and winding make edge offsets independent of draw order.
      p.reverse! if area(p)<0
      p.rotate(p.each_index.min_by{|i|p[i]})
    rescue TypeError
      raise ArgumentError,'Invalid outline coordinates.'
    end
    def triangles(poly)
      p=clean(poly);out=[]
      while p.size>3
        i=p.each_index.find do |j|
          a=p[j-1];b=p[j];c=p[(j+1)%p.size]
          cross(a,b,c)>EPS && !p.each_index.any?{|k|![j,(j-1)%p.size,(j+1)%p.size].include?(k) && cross(a,b,p[k])>=-EPS && cross(b,c,p[k])>=-EPS && cross(c,a,p[k])>=-EPS}
        end
        raise ArgumentError,'Cannot triangulate outline safely.' unless i
        out<<[p[i-1],p[i],p[(i+1)%p.size]];p.delete_at(i)
      end
      out<<p if p.size==3 && area(p)>EPS
      out
    end
    def half(poly,a,b,inside=true)
      out=[]
      poly.each_index do |i|
        p=poly[i];q=poly[(i+1)%poly.size];u=cross(a,b,p);v=cross(a,b,q)
        pin=inside ? u>=-EPS : u<=EPS;qin=inside ? v>=-EPS : v<=EPS
        out<<p if pin
        if pin!=qin && (u-v).abs>EPS
          t=u/(u-v);out<<[p[0]+t*(q[0]-p[0]),p[1]+t*(q[1]-p[1])]
        end
      end
      out=clean(out);out.size>=3 && area(out).abs>EPS ? out : []
    end
    def intersection(poly,convex)
      convex.each_index{|i|poly=half(poly,convex[i],convex[(i+1)%convex.size]);break if poly.empty?};poly
    end
    def subtract_one(poly,convex)
      out=[];rest=poly
      convex.each_index do |i|
        a=convex[i];b=convex[(i+1)%convex.size];piece=half(rest,a,b,false);out<<piece unless piece.empty?
        rest=half(rest,a,b);break if rest.empty?
      end
      out
    end
    def subtract(parts,cutters)
      cutters.each{|c|parts=parts.flat_map{|p|subtract_one(p,c)}};parts
    end
    def clip(parts,cutters)
      parts.flat_map{|p|cutters.filter_map{|c|v=intersection(p,c);v unless v.empty?}}
    end
    def rect(r);[[r[0],r[1]],[r[2],r[1]],[r[2],r[3]],[r[0],r[3]]];end
    def bounds(p);[p.map(&:first).min,p.map(&:last).min,p.map(&:first).max,p.map(&:last).max];end
    def inset(p,width)
      q=p.each_index.map do |i|
        a=p[i-1];b=p[i];c=p[(i+1)%p.size]
        u=[b[0]-a[0],b[1]-a[1]];v=[c[0]-b[0],c[1]-b[1]];ul=Math.hypot(*u);vl=Math.hypot(*v)
        x=[b[0]-u[1]/ul*width,b[1]+u[0]/ul*width];y=[b[0]-v[1]/vl*width,b[1]+v[0]/vl*width]
        den=u[0]*v[1]-u[1]*v[0]
        if den.abs<EPS
          raise ArgumentError,'Outline doubles back along an edge.' if u[0]*v[0]+u[1]*v[1]<=0
          x
        else
          t=((y[0]-x[0])*v[1]-(y[1]-x[1])*v[0])/den
          [x[0]+t*u[0],x[1]+t*u[1]]
        end
      end
      validate(q)
      raise ArgumentError,'Outline is too narrow for the selected perimeter width.' unless area(q)>EPS && area(q)<area(p)
      # Offset cannot invert a short edge or leave the original footprint.
      p.each_index do |i|
        j=(i+1)%p.size
        raise ArgumentError,'A step is too narrow for the selected perimeter width.' if (q[j][0]-q[i][0])*(p[j][0]-p[i][0])+(q[j][1]-q[i][1])*(p[j][1]-p[i][1])<=0
      end
      outside=subtract(triangles(q),triangles(p)).sum{|v|area(v)}
      raise ArgumentError,'Perimeter offset leaves the footprint; reduce its width.' if outside>0.01
      q
    end
    def solid(parent,name,tag,parts,bottom,top,material)
      return if parts.empty? || top-bottom<0.01
      m=Sketchup.active_model;g=parent.entities.add_group;g.name=name;g.layer=m.layers[tag] || m.layers.add(tag)
      loops=union_loops(parts);outers=loops.select{|p|area(p)>0};holes=loops.select{|p|area(p)<0}
      outers.each_with_index do |poly,i|
        piece=outers.size==1 ? g : g.entities.add_group
        piece.name="#{name} part #{i+1}" unless piece==g
        piece.layer=g.layer
        face=piece.entities.add_face(poly.map{|x,y|[x.mm,y.mm,bottom.mm]})
        raise ArgumentError,"Unusable small polygon in #{name}" unless face
        holes.select{|h|contains?(poly,h.first)}.each do |hole|
          cut=piece.entities.add_face(hole.map{|x,y|[x.mm,y.mm,bottom.mm]})
          raise ArgumentError,"Invalid internal boundary in #{name}" unless cut
          piece.entities.erase_entities(cut)
        end
        face=piece.entities.grep(Sketchup::Face).max_by(&:area)
        face.reverse! if face.normal.z<0;face.pushpull((top-bottom).mm)
        piece.entities.grep(Sketchup::Face).each{|f|f.material=material;f.back_material=material}
        raise ArgumentError,"Invalid generated solid: #{name}" unless piece.manifold?
      end
      g.set_attribute('solid_building_group_build','role',tag.sub('SB_','').downcase)
      g
    end
    def contains?(poly,p)
      hit=false
      poly.each_index do |i|
        a=poly[i];b=poly[(i+1)%poly.size]
        return true if on_segment?(a,b,p)
        hit=!hit if (a[1]>p[1])!=(b[1]>p[1]) && p[0]<(b[0]-a[0])*(p[1]-a[1])/(b[1]-a[1])+a[0]
      end
      hit
    end
    # Cancel shared boundaries after splitting T-junctions; then trace true loops.
    # This removes triangulation seams without fusing corner-touching solids.
    def union_loops(parts)
      vertices=parts.flatten(1).map{|p|p.map{|v|v.round(4)}}.uniq;edges={}
      parts.each do |poly|
        poly.each_index do |i|
          a=poly[i];b=poly[(i+1)%poly.size];dx=b[0]-a[0];dy=b[1]-a[1]
          splits=vertices.select{|p|on_segment?(a,b,p)}.sort_by{|p|(p[0]-a[0])*dx+(p[1]-a[1])*dy}
          splits.each_cons(2){|u,v|next if u==v;edges.delete([v,u]) || edges.store([u,v],true)}
        end
      end
      loops=[]
      until edges.empty?
        a,b=edges.keys.first;edges.delete([a,b]);loop_points=[a];previous=a;current=b
        until current==a
          loop_points<<current;candidates=edges.keys.select{|u,_|u==current}.map(&:last)
          raise ArgumentError,'Could not join generated outline boundaries.' if candidates.empty?
          next_point=candidates.max_by do |v|
            u=[current[0]-previous[0],current[1]-previous[1]];w=[v[0]-current[0],v[1]-current[1]]
            Math.atan2(u[0]*w[1]-u[1]*w[0],u[0]*w[0]+u[1]*w[1])
          end
          edges.delete([current,next_point]);previous=current;current=next_point
          raise ArgumentError,'Generated outline loop is invalid.' if loop_points.size>vertices.size+1
        end
        loop_points=clean(loop_points);loops<<loop_points if loop_points.size>=3 && area(loop_points).abs>EPS
      end
      loops
    end
    def from_face(face)
      raise ArgumentError,'Select one horizontal face without internal holes.' unless face.normal.parallel?(Z_AXIS) && face.loops.size==1
      [validate(face.outer_loop.vertices.map{|v|[v.position.x.to_mm,v.position.y.to_mm]}),face.outer_loop.vertices.first.position.z.to_mm]
    end
  end
end
