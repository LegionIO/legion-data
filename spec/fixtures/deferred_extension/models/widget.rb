# frozen_string_literal: true

module Legion
  module Data
    module Model
      module DeferredFixture
        class Widget < Sequel::Model(:native_owner_widgets)
          dataset_module do
            def values_for_owner(**)
              order(:id).select_map(:value)
            end
          end
        end
      end
    end
  end
end
