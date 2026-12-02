# frozen_string_literal: true
module SolidBuildingGroupBuild
  module FloorOpenings
    extend self
    def subtract(rect,holes)
      holes.reduce([rect]) do |pieces,h|
        pieces.flat_map do |r|
          x0=[r[0],h[0]].max;y0=[r[1],h[1]].max;x1=[r[2],h[2]].min;y1=[r[3],h[3]].min
          if x0>=x1 || y0>=y1
            [r]
          else
            [[r[0],r[1],x0,r[3]],[x1,r[1],r[2],r[3]],[x0,r[1],x1,y0],[x0,y1,x1,r[3]]].select{|a|a[2]-a[0]>0.01 && a[3]-a[1]>0.01}
          end
        end
      end
    end
  end
end
