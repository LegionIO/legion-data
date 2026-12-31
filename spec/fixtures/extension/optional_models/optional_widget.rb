# frozen_string_literal: true

module Legion
  module Data
    module Model
      module ExtensionFixture
        class OptionalWidget < Sequel::Model(:native_owner_optional_widgets)
          self.require_valid_table = false
        end
      end
    end
  end
end
