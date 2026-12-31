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
          Legion::Data::Models.validate_shared_binding!(model: model)

          dataset = model.where(namespace: @extension).naked
          case dataset.limit(2).count
          when 0
            model.insert(active: true, namespace: @extension, name: @lex_name)
          when 1
            # Keep the historical receipt, including its original name and ID.
          else
            raise Sequel::Migrator::Error, "Multiple migration receipts for extension namespace #{@extension}"
          end
          dataset
        end
        alias ds schema_dataset
      end
    end
  end
end
