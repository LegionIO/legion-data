# frozen_string_literal: true

require 'legion/logging/helper'
require 'sequel'

module Legion
  module Data
    module Model
      class ValueMetric < Sequel::Model(:value_metrics)
        include Legion::Logging::Helper

        many_to_one :digital_worker, class: 'Legion::Data::Model::DigitalWorker', key: :worker_id, primary_key: :worker_id
      end
    end
  end
end
