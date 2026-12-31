# frozen_string_literal: true

module Legion
  module Extensions
    module DefaultDeferredFixture
      module Data
        module Model
          class Widget < Sequel::Model(:native_owner_widgets); end
        end
      end
    end
  end
end
