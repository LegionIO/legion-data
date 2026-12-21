# frozen_string_literal: true

require 'legion/logging/helper'
require 'sequel'

module Legion
  module Data
    module Model
      module Memory
        class Association < Sequel::Model(:memory_associations)
          include Legion::Logging::Helper

          many_to_one :trace_a, class: 'Legion::Data::Model::Memory::Trace', key: :trace_id_a, primary_key: :trace_id
          many_to_one :trace_b, class: 'Legion::Data::Model::Memory::Trace', key: :trace_id_b, primary_key: :trace_id
        end
      end
    end
  end
end
