# frozen_string_literal: true
module SolidBuildingGroupBuild
  module TraceDisplayLifecycle
    extend self

    def attach(model)
      return unless model && model.valid? && model.respond_to?(:overlays)
      TraceModeLabelOverlayInstaller.install(model) if defined?(TraceModeLabelOverlayInstaller)
      SlabFootprintOverlayInstaller.install(model) if defined?(SlabFootprintOverlayInstaller)
      ZoneReviewOverlayInstaller.install(model) if defined?(ZoneReviewOverlayInstaller)
      TraceSetup.install_model_observers(model) if defined?(TraceSetup)
      model.active_view.invalidate
    end

    class ModelObserver < Sketchup::AppObserver
      def expectsStartupModelNotifications;true;end
      def onOpenModel(model);TraceDisplayLifecycle.attach(model);end
      def onNewModel(model);TraceDisplayLifecycle.attach(model);end
      def onActivateModel(model);TraceDisplayLifecycle.attach(model);end
      def onExtensionsLoaded;TraceDisplayLifecycle.attach(Sketchup.active_model);end
    end

    module ModeHook
      def apply(model=Sketchup.active_model,page=model.pages.selected_page)
        TraceDisplayLifecycle.attach(model)
        super
      end
    end

    def install
      if defined?(TraceViewModes) && !TraceViewModes.singleton_class.ancestors.include?(ModeHook)
        TraceViewModes.singleton_class.prepend(ModeHook)
      end
      unless @observer
        @observer=ModelObserver.new
        Sketchup.add_observer(@observer)
      end
      attach(Sketchup.active_model)
    end
  end
end
SolidBuildingGroupBuild::TraceDisplayLifecycle.install
