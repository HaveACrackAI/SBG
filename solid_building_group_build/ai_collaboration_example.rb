# frozen_string_literal: true
module SolidBuildingGroupBuild
  module AICollaboration
    # Authored demonstration, not a site-fit claim or a supplied house plan.
    def example_layout(model)
      level = active_context(model)
      raise ArgumentError, 'Use an empty collaboration dwelling/floor for the example.' unless rooms(model).empty?
      occupied = visible_rooms(model).flat_map { |_, spec| spec['outline_mm'] }
      offset = occupied.empty? ? 0 : occupied.map(&:first).max + 1500
      areas = [
        ['Garage',0,0,3500,6000], ['Entry',3600,600,4900,3000],
        ['Hall',3600,3100,4900,10000], ['Bed 1',5000,0,9000,3800],
        ['Bed 2',5000,3900,9000,7500], ['Bath',0,6100,3500,8500],
        ['Laundry',0,8600,2900,10000], ['Linen',3000,8600,3500,10000],
        ['WC',5000,7600,6400,10000], ['Pantry',6500,7600,9000,10000],
        ['Living',0,10100,3300,14000], ['Dining',3400,10100,5700,14000],
        ['Kitchen',5800,10100,9000,14000], ['Alfresco',1000,14100,8000,17000]
      ]
      areas.each do |name,x0,y0,x1,y1|
        type = name == 'Alfresco' ? 'Alfresco' : (name == 'Hall' ? 'Circulation' : 'Room')
        put_item(model, name: name, outline_mm: [[x0,y0],[x1,y0],[x1,y1],[x0,y1]].map { |x,y| [x+offset,y] }, item_type: type)
      end
      put_door(model,name:'D1',x_mm:3700+offset,y_mm:600,width_mm:900)
      put_door(model,name:'D2',x_mm:5000+offset,y_mm:1900,width_mm:900,angle_degrees:90,swing_position:'outside_left')
      put_door(model,name:'D3',x_mm:5000+offset,y_mm:5000,width_mm:900,angle_degrees:90,swing_position:'outside_left')
      put_door(model,name:'D4',x_mm:3500+offset,y_mm:6800,width_mm:900,angle_degrees:90)
      put_door(model,name:'CS1',family:'cavity',x_mm:1500+offset,y_mm:8600,width_mm:900)
      model.active_view.zoom(visible_rooms(model).map(&:first))
      page(model).update(PAGE_USE_CAMERA)
      level
    end
  end
end
