# frozen_string_literal: true

require 'legion/logging/helper'
require 'sequel'

module Legion
  module Data
    module Model
      class ExtensionRegistry < Sequel::Model(:extensions_registry)
        include Legion::Logging::Helper
      end
    end
  end
end
