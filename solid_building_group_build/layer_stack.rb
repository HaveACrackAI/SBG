# frozen_string_literal: true

module SolidBuildingGroupBuild
  # Physical intervals only. Existing assembly builders own geometry and datums.
  module LayerStack
    extend self

    VERSION = 1

    def physical_rows(rows)
      raise ArgumentError, 'Layers must be an array.' unless rows.is_a?(Array)
      rows.each do |row|
        raise ArgumentError, 'Choose physical or specification-only for each added layer.' unless row.is_a?(Hash) && (row['core'] || row.key?('physical'))
        raise ArgumentError, 'Physical participation must be on or off.' unless [true,false].include?(row.fetch('physical',true))
        raise ArgumentError, 'Core layers keep their physical role; use inclusion to exclude them.' if row['core'] && row['physical']==false
        raise ArgumentError, 'Specification-only layers cannot be drawn.' if row['physical']==false && row['representation']=='drawn'
      end
      rows.reject{|row|row['physical']==false}
    end

    def resolve(rows, order:, datum:)
      raise ArgumentError, 'Layer stack must be an array.' unless rows.is_a?(Array)
      raise ArgumentError, 'Layer order must be an array.' unless order.is_a?(Array)
      ids=rows.map{|row|row.is_a?(Hash) && row['id']}
      raise ArgumentError, 'Layers need unique nonempty IDs.' unless ids.all?{|id|id.is_a?(String) && !id.empty?} && ids.uniq==ids
      raise ArgumentError, 'Layer order must contain each layer once.' unless order.length==ids.length && order.uniq==order && order.sort==ids.sort
      raise ArgumentError, 'Choose a layer and start/end reference datum.' unless datum.is_a?(Hash) && ids.include?(datum['id']) && %w[start end].include?(datum['face'])
      by_id=rows.to_h{|row|[row['id'],row]}
      intervals={};cursor=0.0
      order.each do |id|
        row=by_id.fetch(id)
        raise ArgumentError, 'Layer inclusion must be on or off.' unless [true,false].include?(row.fetch('enabled',true))
        raise ArgumentError, 'Choose drawn or recorded representation.' unless %w[drawn recorded].include?(row.fetch('representation','drawn'))
        thickness=Float(row.fetch('thickness_mm'))
        raise ArgumentError, 'Layer thickness must be finite and nonnegative.' unless thickness.finite? && thickness>=0
        next if row['infill_of']
        active=row.fetch('enabled',true)
        finish=cursor+(active ? thickness : 0.0)
        raise ArgumentError, 'Layer build-up exceeds a finite dimension.' unless finish.finite?
        intervals[id]={'start_mm'=>cursor,'end_mm'=>finish,'included'=>active,'drawn'=>active && row.fetch('representation','drawn')=='drawn'}
        cursor=finish
      end
      infill_depths=Hash.new{|hash,key|hash[key]={'start'=>0.0,'end'=>0.0}}
      order.each do |id|
        row=by_id.fetch(id)
        next unless row['infill_of']
        parent=intervals[row['infill_of']]
        active=row.fetch('enabled',true)
        raise ArgumentError, 'Cavity infill needs a serial host layer.' unless parent
        raise ArgumentError, 'Included cavity infill needs an included host layer.' if active && !parent['included']
        face=row.fetch('infill_from','start')
        raise ArgumentError, 'Choose the start or end face for cavity infill.' unless %w[start end].include?(face)
        used=infill_depths[row['infill_of']]
        thickness=active ? Float(row.fetch('thickness_mm')) : 0.0
        raise ArgumentError, 'Included infill exceeds its host depth.' if used.values.sum+thickness>parent['end_mm']-parent['start_mm']+0.000001
        a=face=='start' ? parent['start_mm']+used[face] : parent['end_mm']-used[face]
        b=a+(face=='start' ? thickness : -thickness)
        low,high=[a,b].minmax
        intervals[id]={'start_mm'=>low,'end_mm'=>high,'included'=>active,'drawn'=>active && row.fetch('representation','drawn')=='drawn'}
        used[face]+=thickness
      end
      raise ArgumentError, 'Cavity infill cannot define the structural datum.' if by_id.fetch(datum['id'])['infill_of']
      anchor=intervals.fetch(datum['id'])
      raise ArgumentError, 'The reference layer must remain included.' unless anchor['included']
      origin=anchor.fetch(datum['face']+'_mm')
      intervals.each_value{|bounds|bounds['start_mm']-=origin;bounds['end_mm']-=origin}
      {'version'=>VERSION,'order'=>order.dup,'datum'=>datum.dup,'layers'=>intervals,'start_mm'=>-origin,'end_mm'=>cursor-origin,'thickness_mm'=>cursor}
    rescue TypeError, KeyError
      raise ArgumentError, 'Layer stack needs complete numeric thickness and datum records.'
    end
  end
end
