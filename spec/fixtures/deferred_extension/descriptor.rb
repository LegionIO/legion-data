# frozen_string_literal: true

require 'legion/data/helper'

module Legion
  module Extensions
    module DeferredFixture
      module Data
        extend Legion::Data::Helper

        def self.lex_class(**)
          Legion::Extensions::DeferredFixture
        end

        def self.models_class(**)
          Legion::Data::Model::DeferredFixture
        end
      end
    end

    module DefaultDeferredFixture
      module Data
        extend Legion::Data::Helper

        def self.lex_class(**)
          Legion::Extensions::DefaultDeferredFixture
        end
      end
    end
  end
end
