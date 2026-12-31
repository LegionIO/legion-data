# frozen_string_literal: true

module Legion
  module Data
    module Model
      module ExtensionFixture
        class Widget < Sequel::Model(:native_owner_widgets)
          dataset_module do
            def matching(value:, **)
              where(value: value).naked.all
            end
          end
        end
      end
    end
  end
end
