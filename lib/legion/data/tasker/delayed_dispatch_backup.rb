# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'time'

module Legion
  module Data
    module Model
      # The immutable Tasker migrations own this extension schema. Its model
      # is deliberately outside the eagerly loaded base-schema model tree.
      class TaskerDelayedDispatchBackup < Sequel::Model(:tasker_delayed_dispatch_backups)
        include Legion::Logging::Helper

        many_to_one :task, class: 'Legion::Data::Model::Task', key: :task_id

        class << self
          include Legion::Logging::Helper

          def restore!(**)
            Legion::Data::Models.validate_shared_binding!(model: Legion::Data::Model::Task)
            database = Legion::Data::Model::Task.db
            # Requiring again does not rebind a named model. Bind before every
            # recovery, including a fresh connection without the Tasker table.
            set_dataset(database[:tasker_delayed_dispatch_backups])
            all_association_reflections.each { |reflection| reflection[:cache]&.clear }
            backups = all
            backups.each { |backup| restore_backup(backup: backup) }
            { restored: backups.length }
          end

          def restore_backup(backup:, **)
            task_id = backup[:task_id]
            if db.table_exists?(:task_dispatches) && where(Sequel[:tasker_delayed_dispatch_backups][:task_id] => task_id)
               .join(:task_dispatches, task_id: :task_id).any?
              raise ArgumentError, "Cannot roll back dispatched task #{task_id}"
            end

            canonical = backup_values(values: backup[:canonical_values])
            original = backup_values(values: backup[:original_values])
            model = Legion::Data::Model::Task
            unexpected = (canonical.keys | original.keys) - model.columns
            raise ArgumentError, "Cannot roll back task #{task_id} without columns #{unexpected.join(', ')}" unless unexpected.empty?

            selected = model.where(id: task_id, status: 'task.delayed')
            restored = selected.where(canonical).update(original) == 1
            expected = canonical.merge(original)
            raise ArgumentError, "Cannot roll back changed or missing task #{task_id}" unless restored || selected.where(expected).any?

            receipt = where(task_id: task_id, original_values: backup[:original_values], canonical_values: backup[:canonical_values])
                      .where(selected.where(expected).exists)
            if db.table_exists?(:task_dispatches)
              dispatched = model.where(Sequel[:tasks][:id] => task_id).join(:task_dispatches, task_id: Sequel[:tasks][:id]).exists
              receipt = receipt.exclude(dispatched)
            end
            raise ArgumentError, "Cannot remove changed or dispatched backup for task #{task_id}" unless receipt.delete == 1
          end

          def backup_values(values:, **)
            record = Legion::JSON.load(values)
            record.fetch(:payload)
            record[:deadline_at] = Time.parse(record[:deadline_at]).getlocal if record[:deadline_at].is_a?(String)
            record.slice(:payload, :depth, :task_delay, :deadline_at)
          end
        end
      end
    end
  end
end
