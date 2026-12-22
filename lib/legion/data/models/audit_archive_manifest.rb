# frozen_string_literal: true

require 'legion/logging/helper'
require 'sequel'

module Legion
  module Data
    module Model
      class AuditArchiveManifest < Sequel::Model(:audit_archive_manifests)
        include Legion::Logging::Helper
      end
    end
  end
end
