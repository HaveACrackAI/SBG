# frozen_string_literal: true
# The standard loader defines this guard before registering this entrypoint.
SolidBuildingGroupBuild::ReleaseRecovery.boot(File.dirname(__dir__)) do
  require_relative 'main'
end
