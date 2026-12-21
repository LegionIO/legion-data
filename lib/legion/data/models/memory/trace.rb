# frozen_string_literal: true

require 'legion/logging/helper'
require 'sequel'

module Legion
  module Data
    module Model
      module Memory
        class Trace < Sequel::Model(:memory_traces)
          include Legion::Logging::Helper

          one_to_many :associations_as_a, class: 'Legion::Data::Model::Memory::Association', key: :trace_id_a, primary_key: :trace_id
          one_to_many :associations_as_b, class: 'Legion::Data::Model::Memory::Association', key: :trace_id_b, primary_key: :trace_id
        end
      end
    end
  end
end
