# frozen_string_literal: true

require 'legion/logging/helper'
require 'sequel'

module Legion
  module Data
    module Model
      class Tenant < Sequel::Model(:tenants)
        include Legion::Logging::Helper
      end
    end
  end
end
