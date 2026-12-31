# frozen_string_literal: true

require_relative 'model_helpers'

return unless Legion::Data::Model::Apollo::ModelHelpers.table_available?(:apollo_expertise)

module Legion
  module Data
    module Model
      module Apollo
        class Expertise < Sequel::Model(:apollo_expertise)
          include Legion::Logging::Helper

          dataset_module do
            include Legion::Logging::Helper

            def update_batch(rows:, started:, at:, **)
              return 0 if rows.empty?

              fields = { last_active_at: at }
              %i[entry_count proficiency].each do |column|
                changes = rows.each_with_object({}) { |row, values| values[row.fetch(:id)] = row[column] if row.key?(column) }
                fields[column] = Sequel.case(changes, column, :id) unless changes.empty?
              end
              active = Sequel[:last_active_at]
              where(id: rows.map { |row| row.fetch(:id) }).where((active <= started) | Sequel.expr(active => nil)).update(fields)
            end

            def insert_missing(rows:, at:, **)
              return if rows.empty?

              columns = %i[agent_id domain entry_count proficiency]
              values = rows.map { |row| columns.map { |column| row.fetch(column) } }
              candidates = from(:candidates).with(:candidates, db.values(values), args: columns)
              present = model.where(agent_id: Sequel[:candidates][:agent_id], domain: Sequel[:candidates][:domain]).exists
              missing = candidates.exclude(present).select(*columns, Sequel.as(at, :last_active_at))
              insert(columns + [:last_active_at], missing)
              nil
            end
          end
        end
      end
    end
  end
end
