# frozen_string_literal: true
require_relative 'measurement_units'
require_relative 'floor_outline'

module SolidBuildingGroupBuild
  # Trace placement uses explicit project storeys and a user-drawn first flight.
  # All geometry belongs to the stair; the host floor/void is never rebuilt here.
  module StairTraceWorkflow
    extend self
    D = 'solid_building_group_build'
    LAYOUTS = ['Straight', 'Return'].freeze
    TURNS = ['Flat landing', 'Winders'].freeze

    def levels(model, upper_id, unit_id = nil)
      setup = JSON.parse(model.get_attribute(TraceSetup::D, 'trace_setup_json', '{}'))
      registered = Array(setup['levels']).map { |level| BuildingContext.level(model, level, unit_id) }
      upper = registered.find { |level| level['id'].to_s == upper_id.to_s }
      raise ArgumentError, 'The upper storey is not registered in this project.' unless upper
      top = StairTool.finite(upper['rl_mm'], 'upper floor level')
      below = registered.select { |level| StairTool.finite(level['rl_mm'], 'floor level') < top - 0.01 }
      lower = below.max_by { |level| Float(level['rl_mm']) }
      raise ArgumentError, 'Start in an upper Trace view with a registered storey below.' unless lower
      [lower, upper]
    end

    def selected_floor(model, upper_id)
      candidates = model.entities.grep(Sketchup::Group).select do |group|
        group.get_attribute(D, 'timber_floor_spec') && group.get_attribute(D, 'level_id').to_s == upper_id.to_s && BuildingContext.matches?(model, group)
      end
      selected = candidates & model.selection.to_a
      candidates = selected unless selected.empty?
      candidates = candidates.select do |floor|
        data = StairTool.floor_data(floor)
        data['stair_void_plan_mm'] || !Array(data['stair_openings']).empty?
      end
      raise ArgumentError, 'Select one floor on this Trace level with a saved stair opening.' unless candidates.length == 1
      candidates.first
    end

    def opening(floor)
      data = StairTool.floor_data(floor)
      if data['stair_void_plan_mm']
        return [data.fetch('stair_void_id', 'stair_void_plan_mm'), world_outline(floor,data['stair_void_plan_mm'])]
      end
      records = Array(data['stair_openings'])
      raise ArgumentError, 'Choose a floor with exactly one saved stair opening.' unless records.length == 1
      record = records.first
      poly = record['outline_mm'] || FloorOutline.rect(record.fetch('rect'))
      [record.fetch('id', 'stair-1'), world_outline(floor,poly)]
    end

    def world_outline(floor, poly)
      tr=floor.transformation
      raise ArgumentError, 'Use an unscaled horizontal host floor.' unless [tr.xaxis,tr.yaxis,tr.zaxis].all?{|axis|(axis.length.to_f-1.0).abs<0.00001} && tr.zaxis.parallel?(Z_AXIS)
      FloorOutline.validate(poly.map do |x,y|
        point=Geom::Point3d.new(Float(x).mm,Float(y).mm,0).transform(tr)
        [point.x.to_mm,point.y.to_mm]
      end)
    end

    def input_values(model, upper_id, existing = {})
      unit = existing['unit_id'] || BuildingContext.current(model)&.fetch('unit_id', nil)
      lower, upper = upper_id ? levels(model, upper_id, unit) : [{'name'=>'Manual lower floor','rl_mm'=>existing.fetch('lower_ffl',0.0)}, {'name'=>'Manual upper floor','rl_mm'=>existing.fetch('upper_ffl',3000.0)}]
      total = ((Float(upper['rl_mm']) - Float(lower['rl_mm'])) / 180.0).ceil
      labels = ['Layout', 'Return turn', 'Stair width (mm)', 'Going (mm)', 'Total risers', 'Lower-flight risers (return only)', 'Return side']
      defaults = [existing.fetch('layout', 'Straight'), existing.fetch('turn', 'Flat landing'), existing.fetch('width', 1000.0),
                  existing.fetch('going', 250.0), existing.fetch('risers', total), existing.fetch('lower_risers', total / 2), existing.fetch('side', 'Left')]
      lists = [LAYOUTS.join('|'), TURNS.join('|'), '', '', '', '', 'Left|Right']
      keys = %w[layout turn width going risers lower_risers side]
      unless upper_id
        labels += ['Lower finished-floor height (model mm)', 'Upper finished-floor height (model mm)']
        defaults += [lower['rl_mm'], upper['rl_mm']]; lists += ['', '']; keys += %w[lower_ffl upper_ffl]
      end
      values = MeasurementUnits.inputbox(labels, defaults, lists,
                           "SBG stairs: #{lower['name']} to #{upper['name']}", lengths: upper_id ? [2,3] : [2,3,7,8])
      return unless values
      keys.zip(values).to_h.merge('upper_level_id' => upper_id, 'unit_id' => unit)
    end

    def rectangle(x0, y0, x1, y1)
      FloorOutline.rect([x0, y0, x1, y1])
    end

    def layout(values, lower, upper)
      width = StairTool.finite(values['width'], 'stair width')
      going = StairTool.finite(values['going'], 'going')
      count = Integer(values['risers'])
      raise ArgumentError, 'Enter a whole-number riser count of at least two.' unless count >= 2 && Float(values['risers']) == count
      raise ArgumentError, 'Upper finished floor must be above the lower floor.' unless upper > lower
      rise = (upper - lower) / count
      raise ArgumentError, 'Choose Straight or Return.' unless LAYOUTS.include?(values['layout'])
      raise ArgumentError, 'Choose Flat landing or Winders.' unless TURNS.include?(values['turn'])
      raise ArgumentError, 'Choose Left or Right for the return side.' unless %w[Left Right].include?(values['side'])
      raise ArgumentError, 'Stair width is below the 600 mm project minimum.' if width < StairTool::MIN_PROJECT_WIDTH
      raise ArgumentError, 'Riser height is outside the existing 115–190 mm checks.' unless rise.between?(StairTool::MIN_RISER, StairTool::MAX_RISER)
      raise ArgumentError, 'Going is outside the existing 240–355 mm checks.' unless going.between?(StairTool::MIN_GOING, StairTool::MAX_GOING)
      raise ArgumentError, '2R + G is outside the existing 550–700 mm checks.' unless (2 * rise + going).between?(StairTool::MIN_2R_G, StairTool::MAX_2R_G)
      steps = []
      paths = []
      if values['layout'] == 'Straight'
        raise ArgumentError, 'Use 2–18 risers in a straight flight.' unless count.between?(2, 18)
        (1...count).each { |i| steps << {'index' => i, 'poly' => rectangle(0, (i-1)*going, width, i*going), 'kind' => 'Tread'} }
        run = (count - 1) * going
        paths << [[0, 0, lower + rise], [0, run, upper]]
        paths << [[width, 0, lower + rise], [width, run, upper]]
        arrival = rectangle(0, run, width, run + StairTool::MIN_LANDING_CLEARANCE)
        exit_point = [width / 2, run]
      else
        first = Integer(values['lower_risers'])
        raise ArgumentError, 'Enter a whole-number lower-flight riser count.' unless Float(values['lower_risers']) == first
        winders = values['turn'] == 'Winders' ? 4 : 1
        second = count - first - (winders - 1)
        raise ArgumentError, 'Use 2–18 risers in each return flight, allowing for the turning steps.' unless first.between?(2,18) && second.between?(2,18)
        run = (first - 1) * going
        (1...first).each { |i| steps << {'index' => i, 'poly' => rectangle(0, (i-1)*going, width, i*going), 'kind' => 'Tread'} }
        if winders == 1
          steps << {'index' => first, 'poly' => rectangle(0, run, 2*width, run+width), 'kind' => 'Landing'}
        else
          # Two 45-degree winders per quarter turn, following the accepted old
          # architectural representation. Fabrication/walk-line checks are separate.
          turn_polys = [
            [[0,run],[width,run],[0,run+width]],
            [[width,run],[width,run+width],[0,run+width]],
            [[width,run],[2*width,run+width],[width,run+width]],
            [[width,run],[2*width,run],[2*width,run+width]]
          ]
          turn_polys.each_with_index { |poly,i| steps << {'index' => first+i, 'poly' => poly, 'kind' => 'Winder'} }
        end
        (1...second).each do |i|
          steps << {'index' => first+winders-1+i, 'poly' => rectangle(width,run-i*going,2*width,run-(i-1)*going), 'kind' => 'Tread'}
        end
        finish = run - (second-1)*going
        turn_z = lower + first*rise
        next_z = lower + (first+winders-1)*rise
        paths << [[0,0,lower+rise],[0,run,turn_z],[0,run+width,winders==1 ? turn_z : turn_z+rise],
                  [2*width,run+width,next_z],[2*width,run,next_z],[2*width,finish,upper]]
        paths << [[width,0,lower+rise],[width,run,turn_z],[width,run,next_z],[width,finish,upper]]
        arrival = rectangle(width,finish-StairTool::MIN_LANDING_CLEARANCE,2*width,finish)
        exit_point = [1.5*width,finish]
      end
      {'steps' => steps, 'rail_paths' => paths, 'arrival' => arrival, 'exit' => exit_point, 'rise' => rise,
       'width' => width, 'going' => going, 'risers' => count}
    rescue TypeError, ZeroDivisionError
      raise ArgumentError, 'Enter valid whole-number riser counts.'
    end

    def plan_point(point, origin, up, side)
      left = [-up[1] * side, up[0] * side]
      [origin[0] + left[0]*point[0] + up[0]*point[1], origin[1] + left[1]*point[0] + up[1]*point[1]]
    end

    def outside_area(poly, boundary)
      FloorOutline.subtract(FloorOutline.triangles(FloorOutline.validate(poly)), FloorOutline.triangles(FloorOutline.validate(boundary))).sum { |part| FloorOutline.area(part).abs }
    end

    def specification(model, floor, values, origin, up)
      if values['upper_level_id']
        lower, upper = levels(model, values['upper_level_id'], values['unit_id'])
        low = Float(lower['rl_mm']); high = Float(upper['rl_mm'])
      else
        lower = {};low=StairTool.finite(values['lower_ffl'],'lower floor height');high=StairTool.finite(values['upper_ffl'],'upper floor height')
      end
      raise ArgumentError, 'Invalid stair placement point.' unless origin.is_a?(Array) && origin.size==2 && origin.all?{|v|Float(v).finite?}
      raise ArgumentError, 'Invalid flight direction.' unless up.is_a?(Array) && up.size==2 && up.all?{|v|Float(v).finite?} && (Math.hypot(*up)-1).abs<0.001
      p = layout(values, low, high)
      id, void = floor ? opening(floor) : ['manual', []]
      sign = values['side'] == 'Right' ? -1.0 : 1.0
      p['steps'].each do |step|
        step['poly'] = FloorOutline.validate(step['poly'].map { |point| plan_point(point, origin, up, sign) })
        step['top'] = low + step['index'] * p['rise']
      end
      if floor
      raise ArgumentError, 'The host floor no longer belongs to the selected upper storey.' unless floor.get_attribute(D,'level_id').to_s==values['upper_level_id'].to_s
      underside = StairTool.floor_bottom(floor, StairTool.floor_data(floor))
      p['steps'].each do |step|
        next if outside_area(step['poly'], void) <= 0.1
        headroom = underside - step['top']
        raise ArgumentError, "#{step['kind']} #{step['index']} leaves the saved opening with only #{MeasurementUnits.format_length_mm(headroom)} headroom. Move the layout or revise its dimensions." if headroom < StairTool::MIN_HEADROOM
      end
      arrival = FloorOutline.validate(p['arrival'].map { |point| plan_point(point, origin, up, sign) })
      data = StairTool.floor_data(floor)
      floor_poly = world_outline(floor,data['outline_mm'] || FloorOutline.rect(data.fetch('footprint')))
      raise ArgumentError, 'The upper arrival needs 1000 mm of clear floor beyond the stair.' if outside_area(arrival, floor_poly) > 0.1
      overlap = FloorOutline.clip(FloorOutline.triangles(arrival), FloorOutline.triangles(void)).sum { |part| FloorOutline.area(part).abs }
      raise ArgumentError, 'The upper arrival overlaps the floor opening. Move or reverse the layout.' if overlap > 0.1
      end
      p['arrival']=FloorOutline.validate(p['arrival'].map{|point|plan_point(point,origin,up,sign)})
      p['rail_paths'] = p['rail_paths'].map do |path|
        path.map { |x,y,z| plan_point([x,y], origin, up, sign) + [z] }
      end
      p['exit'] = plan_point(p['exit'], origin, up, sign)
      values.merge(p).merge('workflow' => floor ? 'trace' : 'manual', 'lower_ffl' => low, 'upper_ffl' => high,
                            'lower_level_id' => lower['id'], 'host_floor_pid' => floor&.persistent_id,
                            'opening_id' => id, 'opening_outline' => void, 'origin_mm' => origin, 'up_vector' => up,
                            'validation_status' => 'Architectural preview; wall/ceiling collisions, winders and structural design require review')
    end

    def build(model, floor, p, replacing: nil)
      duplicate = floor && model.entities.grep(Sketchup::Group).any? do |group|
        next false if group == replacing
        saved = JSON.parse(group.get_attribute(D,'stair_spec_json','{}')) rescue {}
        saved['host_floor_pid'] == floor.persistent_id && saved['opening_id'] == p['opening_id']
      end
      raise ArgumentError, 'This opening already has a stair. Use Edit on that stair.' if duplicate
      stair = model.entities.add_group
      construction=p.fetch('construction','Timber closed')
      raise ArgumentError,'Unknown stair construction.' unless ['Timber closed','Timber open','Steel open','Floating treads (preview)'].include?(construction)
      thickness=p.fetch('tread_thickness_mm',construction=='Steel open' ? 6.0 : 32.0).to_f
      raise ArgumentError,'Tread thickness must be positive and less than the riser height.' unless thickness>0 && thickness<p['rise']
      closed=construction=='Timber closed'
      steel=construction=='Steel open'
      stair.name = "SB #{p['layout']} #{p['designer_prototype'] ? construction : 'timber'} stair - #{floor ? 'floor linked' : 'manual heights'}"
      stair.layer = model.layers['SB_STAIRS'] || model.layers.add('SB_STAIRS')
      material = Catalogue.material(model,steel ? 'SB Steel stair - preliminary' : 'SB Timber stair - preliminary',steel ? [115,120,125] : [181,142,92])
      tread_material=p['designer_prototype'] ? StairDesignerPrototype.finish_material(model,p['tread_finish'],material) : material
      riser_material=p['designer_prototype'] ? StairDesignerPrototype.finish_material(model,p['riser_finish'],material) : material
      material=StairDesignerPrototype.finish_material(model,p['frame_finish'],material) if p['designer_prototype']
      p['steps'].each do |step|
        FloorOutline.solid(stair, "#{step['kind']} #{step['index']}", 'SB_STAIR_TREADS', [step['poly']], step['top']-thickness, step['top'], tread_material)
        # Architectural closed-riser envelope, retained separately from the tread.
        FloorOutline.solid(stair, "Closed riser #{step['index']}", 'SB_STAIR_RISERS', [step['poly']], step['top']-p['rise'], step['top']-thickness, riser_material) if closed
      end
      ux,uy=p.fetch('up_vector');half=p['width']/2.0; x,y=p['exit']
      end_riser=FloorOutline.validate([[x-uy*half,y+ux*half],[x+uy*half,y-ux*half],
        [x+uy*half+ux*18,y-ux*half+uy*18],[x-uy*half+ux*18,y+ux*half+uy*18]])
      FloorOutline.solid(stair,"Closed riser #{p['risers']}",'SB_STAIR_RISERS',[end_riser],p['upper_ffl']-p['rise'],p['upper_ffl'],riser_material) if closed
      p['rail_paths'].each_with_index do |path, path_index|
        side=p.fetch('rail_sides',[])[path_index] || path_index
        rail=p.fetch(side==0 ? 'left_rail' : 'right_rail','Balustrade')
        stringer_path=p.fetch('stringer_paths',p['rail_paths'])[path_index]
        path.each_cons(2).with_index do |(a,b),segment_index|
          sa,sb=stringer_path[segment_index,2]
          next if Math.sqrt(3.times.sum { |i| (a[i]-b[i])**2 }) < 0.01
          member(model,stair,rail=='Wall grab rail' ? 'Wall grab rail' : 'Stair handrail',a[0..1]+[a[2]+880],b[0..1]+[b[2]+880],40,40,material,'SB_HANDRAILS') unless rail=='None'
          if construction!='Floating treads (preview)' && (sa[2]-sb[2]).abs>0.01 && Math.hypot(sb[0]-sa[0],sb[1]-sa[1])>0.01
            name=steel ? 'Steel plate stringer - section allowance' : 'Timber stringer - section allowance'
            if p['designer_prototype']
              plumb_stringer(model,stair,name,sa,sb,steel ? 8 : 45,250,p['lower_ffl'],material)
            else
              member(model,stair,name,sa[0..1]+[sa[2]-125],sb[0..1]+[sb[2]-125],45,250,material,'SB_STAIR_STRINGERS')
            end
          end
          length=Math.hypot(b[0]-a[0],b[1]-a[1]); number=[(length/100).ceil,1].max
          (rail=='Balustrade' ? (0..number).to_a : []).each do |i|
            t=i.to_f/number; x=a[0]+(b[0]-a[0])*t; y=a[1]+(b[1]-a[1])*t; z=a[2]+(b[2]-a[2])*t
            FloorOutline.solid(stair,'Stair baluster','SB_STAIR_BALUSTERS',[rectangle(x-12.5,y-12.5,x+12.5,y+12.5)],z,z+860,material)
          end
        end
      end
      if floor && p.fetch('void_guard','Balustrade')=='Balustrade'
        p['opening_outline'].each_index do |i|
          a=p['opening_outline'][i];b=p['opening_outline'][(i+1)%p['opening_outline'].length]
          # Split the guard at the arrival edge, leaving only the stair exit open.
          cuts=[0.0,1.0];dx=b[0]-a[0];dy=b[1]-a[1]
          p['arrival'].each_index do |j|
            c=p['arrival'][j];d=p['arrival'][(j+1)%p['arrival'].length]
            den=dx*(d[1]-c[1])-dy*(d[0]-c[0])
            if den.abs>0.00001
              t=((c[0]-a[0])*(d[1]-c[1])-(c[1]-a[1])*(d[0]-c[0]))/den
              u=((c[0]-a[0])*dy-(c[1]-a[1])*dx)/den
              cuts<<t if t.between?(0.0,1.0) && u.between?(0.0,1.0)
            else
              [c,d].each do |point|
                next unless FloorOutline.on_segment?(a,b,point)
                cuts<<((point[0]-a[0])*dx+(point[1]-a[1])*dy)/(dx*dx+dy*dy)
              end
            end
          end
          cuts.uniq.sort.each_cons(2) do |t0,t1|
            next if t1-t0<0.00001
            middle=[a[0]+dx*(t0+t1)/2,a[1]+dy*(t0+t1)/2]
            next if FloorOutline.contains?(p['arrival'],middle)
            q=[a[0]+dx*t0,a[1]+dy*t0];r=[a[0]+dx*t1,a[1]+dy*t1]
            member(model,stair,'Upper void guard rail',q+[p['upper_ffl']+980],r+[p['upper_ffl']+980],40,40,material,'SB_STAIR_VOID_GUARD')
            n=[(Math.hypot(r[0]-q[0],r[1]-q[1])/100).ceil,1].max
            (0..n).each do |j|
              x=q[0]+(r[0]-q[0])*j/n;y=q[1]+(r[1]-q[1])*j/n
              FloorOutline.solid(stair,'Upper void guard baluster','SB_STAIR_VOID_GUARD',[rectangle(x-12.5,y-12.5,x+12.5,y+12.5)],p['upper_ffl'],p['upper_ffl']+960,material)
            end
          end
        end
      end
      add_graphics(model, stair, p)
      stair.set_attribute(D,'kind','stair')
      stair.set_attribute(D,'level_id',p['upper_level_id'])
      BuildingContext.stamp(stair,p.slice('unit_id','level_id'))
      stair.set_attribute(D,'stair_spec_json',p.to_json)
      stair.set_attribute(D,'linked_floor_opening_json',{'opening_id'=>p['opening_id'],'outline_mm'=>p['opening_outline']}.to_json)
      stair.set_attribute(D,'requires_engineering_review',true)
      StairTool.link_stair_to_floor(floor, stair) if floor
      stair
    end

    def plumb_stringer(model,parent,name,a,b,width,depth,bottom,material)
      dx=b[0]-a[0];dy=b[1]-a[1];run=Math.hypot(dx,dy)
      across=Geom::Vector3d.new(-dy/run,dx/run,0)
      profile=[[0,a[2]],[run,b[2]],[run,b[2]-depth],[0,a[2]-depth]]
      clipped=[]
      profile.each_with_index do |point,i|
        previous=profile[(i-1)%profile.length]
        if (point[1]>=bottom)!=(previous[1]>=bottom)
          t=(bottom-previous[1])/(point[1]-previous[1])
          clipped<<[previous[0]+t*(point[0]-previous[0]),bottom]
        end
        clipped<<point if point[1]>=bottom
      end
      points=clipped.map{|distance,z|Geom::Point3d.new((a[0]+dx*distance/run-across.x*width/2).mm,(a[1]+dy*distance/run-across.y*width/2).mm,z.mm)}
      group=parent.entities.add_group;group.name=name;group.layer=model.layers['SB_STAIR_STRINGERS']||model.layers.add('SB_STAIR_STRINGERS')
      face=group.entities.add_face(points)
      raise ArgumentError,'Invalid stringer end profile.' unless face
      face.reverse! if face.normal.dot(across)<0
      face.pushpull(width.mm)
      group.entities.grep(Sketchup::Face).each{|f|f.material=material;f.back_material=material}
      raise ArgumentError,'Invalid stringer solid.' unless group.manifold?
      group
    end

    def member(model,parent,name,a,b,width,depth,material,tag)
      start=Geom::Point3d.new(a.map(&:mm));finish=Geom::Point3d.new(b.map(&:mm))
      axis=finish-start;length=axis.length;raise ArgumentError,'Zero-length stair member.' if length.to_mm<0.01
      axis.normalize!
      across=axis.parallel?(Z_AXIS) ? X_AXIS : axis.cross(Z_AXIS).normalize
      up=across.cross(axis).normalize
      points=[[-1,-1],[1,-1],[1,1],[-1,1]].map{|x,y|start.offset(across,x*width.mm/2).offset(up,y*depth.mm/2)}
      group=parent.entities.add_group;group.name=name;group.layer=model.layers[tag] || model.layers.add(tag)
      face=group.entities.add_face(points);raise ArgumentError,'Invalid stair member face.' unless face
      face.reverse! if face.normal.dot(axis)<0;face.pushpull(length)
      group.entities.grep(Sketchup::Face).each{|f|f.material=material;f.back_material=material}
      raise ArgumentError,'Invalid stair member solid.' unless group.manifold?
      group
    end

    def add_graphics(model, stair, p)
      tag=model.layers['SB_STAIR_PLAN_GRAPHICS'] || model.layers.add('SB_STAIR_PLAN_GRAPHICS')
      [p['lower_ffl'],p['upper_ffl']].each do |level|
        g=stair.entities.add_group; g.name="SB Stair plan numbers and UP arrow - FFL #{level.round}";g.layer=tag
        g.set_attribute(D,'role','stair_plan_graphics');g.set_attribute(D,'plan_floor_level_mm',level)
        z=level+1990
        centres=p['steps'].map do |step|
          poly=step['poly']; point=[poly.sum(&:first)/poly.length,poly.sum(&:last)/poly.length]
          g.entities.add_text(step['index'].to_s,[point[0].mm,point[1].mm,z.mm]) if step['index'].even?
          point
        end
        line=centres+[p['exit']]
        g.entities.add_edges(line.map { |x,y| [x.mm,y.mm,z.mm] })
        a,b=line[-2],line[-1];dx=b[0]-a[0];dy=b[1]-a[1];length=Math.hypot(dx,dy)
        if length>0.01
          [-1,1].each { |s| g.entities.add_edges([b[0].mm,b[1].mm,z.mm],[(b[0]-dx/length*180-s*dy/length*120).mm,(b[1]-dy/length*180+s*dx/length*120).mm,z.mm]) }
        end
        g.entities.add_text('UP',[b[0].mm,b[1].mm,z.mm])
      end
    end

    def create(model, floor, p, replacing: nil)
      raise ArgumentError, 'The active model changed. Restart the stair tool.' unless model == Sketchup.active_model
      raise ArgumentError, 'The host floor is no longer available.' if floor && !floor.valid?
      # Recheck after drawing and before commit; do not trust a stale preview.
      p=p['workflow']=='outline' ? fit_outline(model,floor,p,p['drawn_outline']) : specification(model,floor,p,p['origin_mm'],p['up_vector'])
      host_note=floor ? 'Saved opening and floor remain unchanged.' : 'Manual placement: no floor-opening or headroom fit check.'
      message="#{p['layout']} stair#{p['layout']=='Return' ? " — #{p['turn']}" : ''}\n#{p['risers']} risers at #{MeasurementUnits.format_length_mm(p['rise'])}; #{MeasurementUnits.format_length_mm(p['going'])} going\nLower/upper FFL: #{MeasurementUnits.format_length_mm(p['lower_ffl'])} / #{MeasurementUnits.format_length_mm(p['upper_ffl'])}\n#{host_note}\nCheck walls, ceilings, handrails and turning-step dimensions against your design.\n\nCreate this stair?"
      return unless UI.messagebox(message,MB_YESNO)==IDYES
      SolidBuildingGroupBuild.with_operation('SBG Trace stair') do |m|
        new_stair=build(m,floor,p,replacing: replacing)
        if replacing
          StairTool.unlink_stair_from_floor(floor,replacing) if floor
          m.entities.erase_entities(replacing)
        end
        m.selection.clear;m.selection.add(new_stair)
      end
    end

    def start(model)
      raise ArgumentError, 'Exit group editing before creating stairs.' if model.active_path
      trace=ComponentBrowser.active_trace_level(model)
      id=trace[0]['id'];levels(model,id)
      floor=selected_floor(model,id);opening(floor)
      model.select_tool(OutlineDraw.new(model,floor,{'upper_level_id'=>id}))
    rescue StandardError=>e
      UI.messagebox("SBG stairs: #{e.message}")
    end

    def edit(old, saved)
      model=Sketchup.active_model
      saved = saved.merge(BuildingContext.inherited(model, old).reject { |_key,value| value.nil? })
      raise ArgumentError, 'Exit group editing before editing stairs.' if model.active_path
      floor=saved['host_floor_pid'] && model.find_entity_by_persistent_id(saved['host_floor_pid'])
      raise ArgumentError, 'The linked floor was not found.' if saved['host_floor_pid'] && !(floor && floor.valid?)
      if saved['workflow']=='outline'
        values=StairDesignerPrototype.settings(model,floor,saved)
        return unless values
        StairDesignerPrototype.preview(model,floor,values,old)
        return
      end
      values=input_values(model,saved['upper_level_id'],saved);return unless values
      p=specification(model,floor,values,saved['origin_mm'],saved['up_vector'])
      create(model,floor,p,replacing:old)
    rescue StandardError=>e
      UI.messagebox("SBG stairs: #{e.message}")
    end

    def start_manual(model)
      raise ArgumentError, 'Exit group editing before creating stairs.' if model.active_path
      heights=MeasurementUnits.inputbox(['Lower finished-floor height (model mm)','Upper finished-floor height (model mm)'],[0.0,3000.0],'Manual stair heights', lengths: [0,1])
      return unless heights
      values={'lower_ffl'=>StairTool.finite(heights[0],'lower floor height'),'upper_ffl'=>StairTool.finite(heights[1],'upper floor height')}
      raise ArgumentError,'Upper floor must be above the lower floor.' unless values['upper_ffl']>values['lower_ffl']
      model.select_tool(OutlineDraw.new(model,nil,values))
    rescue StandardError=>e
      UI.messagebox("SBG stairs: #{e.message}")
    end

    class Draw
      def initialize(model,floor,values)
        @model,@floor,@values=model,floor,values
        @input=Sketchup::InputPoint.new;@anchor=Sketchup::InputPoint.new
        @z=values['upper_level_id'] ? Float(StairTraceWorkflow.levels(model,values['upper_level_id'])[1]['rl_mm']) : Float(values['upper_ffl'])
      end
      def activate
        Sketchup.status_text='Click the lower-flight start edge in plan, then point along its direction of rise. Shift locks inference.'
      end
      def onMouseMove(_flags,x,y,view)
        @origin ? @input.pick(view,x,y,@anchor) : @input.pick(view,x,y)
        @point=[@input.position.x.to_mm,@input.position.y.to_mm] if @input.valid?
        @preview=nil;@candidate=nil;@error=nil
        if @origin && @point
          dx=@point[0]-@origin[0];dy=@point[1]-@origin[1];length=Math.hypot(dx,dy)
          if length>1
            @up=[dx/length,dy/length]
            lower=@values['upper_level_id'] ? Float(StairTraceWorkflow.levels(@model,@values['upper_level_id'])[0]['rl_mm']) : Float(@values['lower_ffl'])
            @candidate=StairTraceWorkflow.layout(@values,lower,@z)
            sign=@values['side']=='Right' ? -1 : 1
            @candidate['steps'].each{|step|step['poly']=step['poly'].map{|p|StairTraceWorkflow.plan_point(p,@origin,@up,sign)}}
            @preview=StairTraceWorkflow.specification(@model,@floor,@values,@origin,@up)
          end
        end
        view.tooltip=@error || (@preview ? 'Click to confirm stair layout' : @input.tooltip)
        view.invalidate
      rescue ArgumentError=>e
        @error=e.message;view.tooltip=@error;view.invalidate
      end
      def onLButtonDown(flags,x,y,view)
        onMouseMove(flags,x,y,view);return unless @point
        unless @origin
          @origin=@point.dup
          if @floor
            corner=StairTraceWorkflow.opening(@floor)[1].min_by do |px,py|
              screen=view.screen_coords(Geom::Point3d.new(px.mm,py.mm,@z.mm))
              Math.hypot(screen.x-x,screen.y-y)
            end
            screen=view.screen_coords(Geom::Point3d.new(corner[0].mm,corner[1].mm,@z.mm))
            @origin=corner.dup if Math.hypot(screen.x-x,screen.y-y)<=12
          end
          @anchor=Sketchup::InputPoint.new(Geom::Point3d.new(@origin[0].mm,@origin[1].mm,@z.mm))
          return
        end
        return UI.messagebox(@error || 'Choose a flight direction.') unless @preview
        p=@preview;@model.select_tool(nil);StairTraceWorkflow.create(@model,@floor,p)
      rescue StandardError=>e
        UI.messagebox("SBG stairs: #{e.message}")
      end
      def draw(view)
        @input.draw(view) if @input.valid?
        shown=@preview || @candidate
        return unless shown
        view.drawing_color=@preview ? 'magenta' : 'red';view.line_width=3
        shown['steps'].each do |step|
          view.draw(GL_LINE_LOOP,step['poly'].map{|x,y|[x.mm,y.mm,@z.mm]})
        end
      end
      def onKeyDown(key,_repeat,_flags,view)
        view.lock_inference(@anchor,@input) if key==CONSTRAIN_MODIFIER_KEY && @origin && @input.valid?
      end
      def onKeyUp(key,_repeat,_flags,view)
        view.lock_inference if key==CONSTRAIN_MODIFIER_KEY
      end
      def onCancel(_reason,view);view.lock_inference;@model.select_tool(nil);end
      def deactivate(view);view.lock_inference;view.invalidate;end
    end
  end
end
require_relative 'stair_outline_workflow'
require_relative 'stair_designer_prototype'
