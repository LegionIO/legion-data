# frozen_string_literal: true

require 'legion/data/local'

module Legion
  module Data
    module Model
      module Local
        class TestItem < Sequel::Model(Legion::Data::Local.connection).Model(:test_items)
          include Legion::Logging::Helper
          extend Legion::Data::Model::Local

          dataset_module do
            where :active, active: true
          end
        end
      end
    end
  end
end
