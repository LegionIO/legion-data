# frozen_string_literal: true

require 'legion/logging/helper'
require 'sequel'

module Legion
  module Data
    module Model
      # Extend a named local model only after its owner has migrated the schema.
      # Keep its table, filters, and dataset methods when another SQLite handle
      # opens the store. Never retarget a class shared by other connections.
      module Local
        include Legion::Logging::Helper

        def on(database: Legion::Data::Local.connection, **)
          raise ArgumentError, 'expected a local SQLite database' unless database.is_a?(Sequel::Database) && database.database_type == :sqlite

          # A loaded Sequel instance would save through its class's first db.
          # Return hashes so every write must go through the scoped relation.
          relation = dataset.naked
          return relation if relation.db.equal?(database)

          relation.class.new(database).clone(relation.opts)
        end
      end
    end
  end
end
