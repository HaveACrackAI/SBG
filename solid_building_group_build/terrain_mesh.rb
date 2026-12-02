# frozen_string_literal: true

module SolidBuildingGroupBuild
  # Planar triangulation retains measured vertices instead of averaging a grid.
  module TerrainMesh
    extend self

    def cross(a, b, c)
      (b[0]-a[0])*(c[1]-a[1])-(b[1]-a[1])*(c[0]-a[0])
    end

    def triangle(a, b, c, points)
      area = cross(points[a], points[b], points[c])
      return nil if area.abs < 1.0e-10
      area.positive? ? [a,b,c] : [a,c,b]
    end

    def convex_hull(points, include_collinear: false)
      ordered = points.each_index.sort_by { |i| points[i][0,2] }
      halves = [ordered,ordered.reverse].map do |indices|
        hull = []
        indices.each do |i|
          while hull.length >= 2
            turn = cross(points[hull[-2]],points[hull[-1]],points[i])
            break if include_collinear ? turn >= -1.0e-10 : turn > 1.0e-10
            hull.pop
          end
          hull << i
        end
        hull[0...-1]
      end
      halves.flatten
    end

    def boundary_height(x, y, measured_hull)
      nearest = measured_hull.each_with_index.map do |a,i|
        b = measured_hull[(i+1)%measured_hull.length]
        dx,dy = b[0]-a[0],b[1]-a[1]
        fraction = [[((x-a[0])*dx+(y-a[1])*dy)/(dx*dx+dy*dy),0.0].max,1.0].min
        distance2 = (x-a[0]-fraction*dx)**2+(y-a[1]-fraction*dy)**2
        [distance2,a[2]+fraction*(b[2]-a[2])]
      end.min_by(&:first)
      nearest[1]
    end

    def triangulate(points)
      raise 'Terrain needs at least three distinct controls.' if points.length < 3
      hull = convex_hull(points)
      raise 'Terrain controls have no planar extent.' if hull.length < 3
      triangles = (1...hull.length-1).filter_map { |i| triangle(hull[0],hull[i],hull[i+1],points) }
      ordered = points.each_index.sort_by { |i| points[i][0,2] }
      (ordered-hull).each { |index| insert_point!(triangles,points,index) }
      triangles = triangles.uniq { |tri| tri.sort }
      delaunay!(triangles,points)
    end

    def delaunay!(triangles, points)
      (points.length*2).times do
        changed = false
        edges = Hash.new { |hash,key| hash[key] = [] }
        triangles.each_with_index { |tri,i| tri.each_with_index { |a,j| edges[[a,tri[(j+1)%3]].sort] << i } }
        edges.each do |edge,owners|
          next unless owners.length == 2
          i,j = owners
          next unless (edge-triangles[i]).empty? && (edge-triangles[j]).empty?
          a,b = edge; c = (triangles[i]-edge).first; d = (triangles[j]-edge).first
          next unless crossing?(points[a],points[b],points[c],points[d])
          x,y,z = triangles[i].map { |index| [points[index][0]-points[d][0],points[index][1]-points[d][1]] }
          determinant = (x[0]**2+x[1]**2)*(y[0]*z[1]-y[1]*z[0]) -
                        (y[0]**2+y[1]**2)*(x[0]*z[1]-x[1]*z[0]) +
                        (z[0]**2+z[1]**2)*(x[0]*y[1]-x[1]*y[0])
          next unless determinant > 1.0e-10
          triangles[i] = triangle(c,d,a,points)
          triangles[j] = triangle(d,c,b,points)
          changed = true
        end
        return triangles unless changed
      end
      raise 'Terrain triangulation did not converge within its bounded check.'
    end

    def insert_point!(triangles, points, index)
      point = points[index]
      containing = triangles.find do |tri|
        tri.each_with_index.all? { |a,i| cross(points[a],points[tri[(i+1)%3]],point) >= -1.0e-10 }
      end
      raise 'Terrain control could not be inserted into the mesh.' unless containing
      near_edge = containing.each_with_index.map { |a,i| [a,containing[(i+1)%3]] }.find do |a,b|
        cross(points[a],points[b],point).abs <= 1.0e-9*Math.hypot(points[b][0]-points[a][0],points[b][1]-points[a][1])
      end
      owners = near_edge ? triangles.select { |tri| (near_edge-tri).empty? } : [containing]
      triangles.reject! { |tri| owners.include?(tri) }
      edges = Hash.new(0)
      owners.each do |tri|
        tri.each_with_index { |a,i| edges[[a,tri[(i+1)%3]].sort] += 1 }
      end
      edges.each do |(a,b),count|
        next unless count == 1
        replacement = triangle(a,b,index,points)
        triangles << replacement if replacement
      end
      triangles
    end

    def crossing?(a, b, c, d)
      x,y = cross(a,b,c),cross(a,b,d)
      z,w = cross(c,d,a),cross(c,d,b)
      ((x > 1.0e-12 && y < -1.0e-12) || (y > 1.0e-12 && x < -1.0e-12)) &&
        ((z > 1.0e-12 && w < -1.0e-12) || (w > 1.0e-12 && z < -1.0e-12))
    end

    def crossed_triangle?(a, b, tri, points)
      low, high = 0.0, 1.0
      tri.each_with_index do |u,i|
        v = tri[(i+1)%3]
        first = cross(points[u],points[v],a)
        delta = cross(points[u],points[v],b)-first
        if delta.abs < 1.0e-14
          return false if first < -1.0e-12
        elsif delta.positive?
          low = [low,-first/delta].max
        else
          high = [high,-first/delta].min
        end
      end
      return false unless high-low > 1.0e-12
      mid = (low+high)/2.0
      p = [a[0]+mid*(b[0]-a[0]),a[1]+mid*(b[1]-a[1])]
      tri.each_with_index.all? { |u,i| cross(points[u],points[tri[(i+1)%3]],p) > 1.0e-12 }
    end

    def polygon_triangles(chain, points)
      return [] if chain.length < 3
      area = chain.each_with_index.sum do |a,i|
        b = chain[(i+1)%chain.length]
        points[a][0]*points[b][1]-points[b][0]*points[a][1]
      end
      chain = chain.reverse if area.negative?
      result = []
      while chain.length > 3
        ear = chain.each_index.find do |i|
          a,b,c = chain[(i-1)%chain.length],chain[i],chain[(i+1)%chain.length]
          next false if cross(points[a],points[b],points[c]) <= 1.0e-10
          (chain-[a,b,c]).none? do |index|
            p = points[index]
            cross(points[a],points[b],p) >= -1.0e-10 &&
              cross(points[b],points[c],p) >= -1.0e-10 &&
              cross(points[c],points[a],p) >= -1.0e-10
          end
        end
        raise 'A surveyed contour strip could not be triangulated.' unless ear
        result << triangle(chain[(ear-1)%chain.length],chain[ear],chain[(ear+1)%chain.length],points)
        chain.delete_at(ear)
      end
      last = triangle(*chain,points)
      result << last if last
      result
    end

    def constrain!(triangles, points, segments)
      locked = []
      segments.each do |start, finish|
        next if start == finish
        a,b = points[start],points[finish]
        dx,dy = b[0]-a[0],b[1]-a[1]
        length2 = dx*dx+dy*dy
        raise 'Invalid terrain constraint endpoints.' unless length2.finite? && length2.positive?
        # Existing collinear survey vertices split a requested breakline.
        chain = points.each_index.select do |i|
          p = points[i]; t = ((p[0]-a[0])*dx+(p[1]-a[1])*dy)/length2
          t >= -1.0e-9 && t <= 1+1.0e-9 && cross(a,b,p).abs <= 1.0e-8
        end.sort_by { |i| (points[i][0]-a[0])*dx+(points[i][1]-a[1])*dy }
        chain.each_cons(2) do |u,v|
          target = [u,v].sort
          edges = Hash.new { |hash,key| hash[key] = [] }
          triangles.each_with_index { |tri,i| tri.each_with_index { |p,j| edges[[p,tri[(j+1)%3]].sort] << i } }
          unless edges.key?(target)
            crossed = edges.keys.select { |p,q| crossing?(points[u],points[v],points[p],points[q]) }
            raise 'Survey contour breaklines cross one another.' unless (crossed & locked).empty?
            owners = triangles.each_index.select { |i| crossed_triangle?(points[u],points[v],triangles[i],points) }
            raise "A parcel or contour segment is outside the terrain mesh: #{points[u].inspect} to #{points[v].inspect}." if owners.empty?
            strip = owners.map { |i| triangles[i] }
            counts = Hash.new(0)
            strip.each { |tri| tri.each_with_index { |p,i| counts[[p,tri[(i+1)%3]].sort] += 1 } }
            boundary = Hash.new { |hash,key| hash[key] = [] }
            counts.each do |(p,q), count|
              next unless count == 1
              boundary[p] << q; boundary[q] << p
            end
            unless boundary.values.all? { |neighbours| neighbours.length == 2 } && boundary.key?(u) && boundary.key?(v)
              bad_vertices = boundary.select { |_key, neighbours| neighbours.length != 2 }.map { |key,neighbours| [key,points[key],neighbours] }
              raise "Invalid surveyed contour strip boundary: #{u},#{v}; endpoints #{boundary.key?(u)},#{boundary.key?(v)}; #{bad_vertices.inspect}."
            end
            chains = boundary[u].map do |first|
              path = [u,first]
              until path.last == v
                next_point = (boundary[path.last]-[path[-2]]).first
                raise 'Surveyed contour strip does not connect its endpoints.' if path.include?(next_point)
                path << next_point
              end
              path
            end
            replacement = chains.flat_map { |path| polygon_triangles(path,points) }
            (strip.flatten.uniq-replacement.flatten.uniq).each { |index| insert_point!(replacement,points,index) }
            removed_area = strip.sum { |p,q,r| cross(points[p],points[q],points[r])/2.0 }
            added_area = replacement.sum { |p,q,r| cross(points[p],points[q],points[r])/2.0 }
            raise 'Survey contour insertion changed terrain coverage.' if (removed_area-added_area).abs > [removed_area.abs*1.0e-8,1.0e-7].max
            triangles.replace(triangles.each_with_index.reject { |_tri,i| owners.include?(i) }.map(&:first)+replacement)
          end
          new_edges = triangles.flat_map { |tri| tri.each_with_index.map { |p,i| [p,tri[(i+1)%3]].sort } }.uniq
          raise 'Terrain contour insertion lost a required edge.' unless ([target]+locked-new_edges).empty?
          raise 'Terrain contour insertion duplicated a triangle.' unless triangles.map(&:sort).uniq.length == triangles.length
          locked << target
        end
      end
      triangles
    end
  end
end
