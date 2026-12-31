# frozen_string_literal: true

require 'sequel/extensions/migration'
require 'legion/logging/helper'

module Legion
  module Data
    module Migration
      # Extension migrations retain their original row in the shared journal.
      class Extension < Sequel::IntegerMigrator
        include Legion::Logging::Helper

        def initialize(path, extension, lex_name, **opts)
          @path = path
          @extension = extension
          @lex_name = lex_name
          schema_dataset
          super(Legion::Data::Connection.sequel, path, opts)
        end

        def default_schema_column(**)
          :schema_version
        end

        def default_schema_table(**)
          :extensions
        end

        def schema_dataset(**)
          model = Legion::Data::Model::Extension
          raise Sequel::Error, 'Extension model is not bound to the current shared database' unless model.db.equal?(Legion::Data::Connection.sequel)

          dataset = model.where(namespace: @extension).naked
          return dataset if dataset.any?

          model.insert(active: true, namespace: @extension, name: @lex_name)
          dataset
        end
        alias ds schema_dataset
      end
    end
  end
end
