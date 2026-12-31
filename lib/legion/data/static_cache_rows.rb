# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Data
    # Sequel installs its lookup methods before fetching the initial rows.
    # Hand the successful warmup read to its native row-loading hook so a
    # failed first query leaves the named model's ordinary lookups intact.
    module StaticCacheRows
      include Legion::Logging::Helper

      def self.install(model:, rows:, **)
        model.extend(self)
        model.instance_exec(rows) do |initial|
          @legion_initial_static_cache_rows = initial
          plugin :static_cache
        ensure
          @legion_initial_static_cache_rows = nil
        end
      end

      private

      def load_static_cache_rows
        @legion_initial_static_cache_rows
      end
    end
  end
end
