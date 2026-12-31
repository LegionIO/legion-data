# frozen_string_literal: true

require_relative 'model_helpers'

return unless Legion::Data::Model::Apollo::ModelHelpers.table_available?(:apollo_entries)

module Legion
  module Data
    module Model
      module Apollo
        class Entry < Sequel::Model(:apollo_entries)
          include Legion::Logging::Helper

          one_to_many :outgoing_relations, class: 'Legion::Data::Model::Apollo::Relation',
                                           key:   :from_entry_id
          one_to_many :incoming_relations, class: 'Legion::Data::Model::Apollo::Relation',
                                           key:   :to_entry_id
          one_to_many :access_logs, class: 'Legion::Data::Model::Apollo::AccessLog',
                                    key:   :entry_id

          dataset_module do
            include Legion::Logging::Helper

            def reinforce(boost:, count_access: false, updated_at: Time.now, **attributes)
              confidence = Sequel[:confidence] + boost
              fields = attributes.except(:confidence, :access_count, 'confidence', 'access_count', 'updated_at')
              fields[:confidence] = Sequel.case({ (confidence > 1.0) => 1.0 }, confidence)
              fields[:updated_at] = updated_at
              fields[:access_count] = Sequel[:access_count] + 1 if count_access
              update(fields)
            end
          end
        end
      end
    end
  end
end
