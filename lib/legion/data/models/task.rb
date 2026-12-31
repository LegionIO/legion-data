# frozen_string_literal: true

require 'digest'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/data/task/status'
require 'time'

module Legion
  module Data
    module Model
      class Task < Sequel::Model
        include Legion::Logging::Helper

        TERMINAL_STATUSES = (Legion::Data::Task::Status::TERMINAL_STATUSES +
                             Legion::Data::Task::Status::LEGACY_TERMINAL_STATUSES).freeze

        many_to_one :function
        many_to_one :relationship
        one_to_many :task_log
        one_to_many :task_logs, class: 'Legion::Data::Model::TaskLog'
        many_to_one :parent, class: self
        one_to_many :children, key: :parent_id, class: self
        many_to_one :master, class: self
        one_to_many :slave, key: :master_id, class: self
        one_to_many :slaves, key: :master_id, class: self
        many_to_one :digital_worker, key: :worker_id, primary_key: :worker_id

        def self.idempotency_key_for(payload)
          Digest::SHA256.hexdigest(Legion::JSON.dump(canonical_payload(payload)))
        end

        def self.delayed_with_targets(**)
          left_join(:functions, id: :function_id)
            .left_join(:runners, id: Sequel[:functions][:runner_id])
            .left_join(:extensions, id: Sequel[:runners][:extension_id])
            .left_join(:relationships, id: Sequel[:tasks][:relationship_id])
            .where(Sequel[:tasks][:status] => 'task.delayed')
            .select_all(:tasks)
            .select_append(Sequel[:relationships][:delay].as(:relationship_delay), Sequel[:relationships][:chain_id],
                           Sequel[:functions][:name].as(:function_name), Sequel[:runners][:namespace].as(:runner_class),
                           Sequel[:runners][:id].as(:runner_id), Sequel[:runners][:queue], Sequel[:runners][:routing_key],
                           Sequel[:extensions][:exchange])
            .order(Sequel[:tasks][:created], Sequel[:tasks][:id]).naked.all
        end

        def self.pending_delayed(now:, limit:, default_delay:, stopped_parent_statuses:, **)
          raise ArgumentError, 'limit must be a non-negative integer' unless limit.is_a?(Integer) && limit >= 0
          return [] if limit.zero?

          task = Sequel[:tasks]
          parent = Sequel[:tasker_parent]
          eligible = delayed_due_predicate(now: now, default_delay: default_delay) |
                     Sequel.~(task[:cancelled_at] => nil) | Sequel.~(parent[:cancelled_at] => nil)
          eligible |= Sequel.expr(parent[:status] => stopped_parent_statuses) unless stopped_parent_statuses.empty?
          relation = left_join(Sequel.as(:tasks, :tasker_parent), id: task[:parent_id])
                     .where(task[:status] => 'task.delayed').select_all(:tasks)
                     .select_append(parent[:status].as(:parent_status), parent[:cancelled_at].as(:parent_cancelled_at))
          if columns.include?(:deadline_at)
            eligible |= (task[:deadline_at] <= now) | (parent[:deadline_at] <= now)
            relation = relation.select_append(parent[:deadline_at].as(:parent_deadline_at))
          end
          relation.where(eligible).order(task[:created], task[:id]).limit(limit).naked.all
        end

        def self.delayed_due_predicate(now:, default_delay:, **)
          task = Sequel[:tasks]
          delay = case db.database_type
                  when :sqlite
                    Sequel.function(:coalesce, task[:task_delay], Sequel.function(:json_extract, task[:payload], '$.delay'), default_delay)
                  when :postgres
                    Sequel.function(:coalesce, task[:task_delay],
                                    Sequel.cast(Sequel.function(:json_extract_path_text, Sequel.cast(task[:payload], :json), 'delay'), Float), default_delay)
                  when :mysql
                    Sequel.function(:coalesce, task[:task_delay],
                                    Sequel.function(:json_unquote, Sequel.function(:json_extract, task[:payload], '$.delay')), default_delay)
                  end
          case db.database_type
          when :sqlite
            Sequel.function(:julianday, task[:created], Sequel.join([delay, ' seconds'])) <= Sequel.function(:julianday, now)
          when :postgres
            Sequel.extract(:epoch, Sequel.expr(now) - task[:created]) >= delay
          when :mysql
            Sequel.function(:unix_timestamp, task[:created]) + delay <= Sequel.function(:unix_timestamp, now)
          else
            task[:created] <= now
          end
        end

        def self.purge_candidates(cutoff:, statuses:, limit:, **)
          raise ArgumentError, 'limit must be a non-negative integer' unless limit.is_a?(Integer) && limit >= 0
          return [] if limit.zero?

          task = Sequel[:tasks]
          relation = where(task[:status] => statuses).where(task[:created] <= cutoff)
          %i[schedule_logs schedule_occurrences].each do |table|
            next unless db.table_exists?(table)

            relation = relation.left_join(table, task_id: task[:id]).where(Sequel[table][:task_id] => nil)
          end
          relation.order(task[:created], task[:id]).limit(limit).select_map(task[:id])
        end

        def self.find_active_by_idempotency_key(key, now: Time.now)
          return nil if key.to_s.empty?
          return nil unless columns.include?(:idempotency_key)

          where(idempotency_key: key)
            .exclude(status: TERMINAL_STATUSES)
            .where { (idempotency_expires_at =~ nil) | (idempotency_expires_at > now) }
            .reverse_order(:created, :id)
            .first
        end

        def self.create_idempotent(values, payload: nil, idempotency_key: nil, ttl: nil)
          key = idempotency_key || idempotency_key_for(payload || values)
          existing = find_active_by_idempotency_key(key)
          return existing if existing

          expires_at = ttl ? Time.now + ttl : nil
          create(values.merge(idempotency_key: key, idempotency_expires_at: expires_at))
        end

        def cancelled?
          !cancelled_at.nil?
        end

        # Tasker owns the historical schema migration. Load its shared model
        # only after that migration, and bind recovery to this Task database.
        def self.restore_delayed_dispatch_backups!(**)
          Legion::Data::Models.validate_shared_binding!(model: self)
          require 'legion/data/tasker/delayed_dispatch_backup'
          Legion::Data::Model::TaskerDelayedDispatchBackup.restore!
        end

        def self.canonical_payload(value)
          case value
          when Hash
            value.keys.map(&:to_s).sort.to_h do |key|
              [key, canonical_payload(value.fetch(key) { value.fetch(key.to_sym) })]
            end
          when Array
            value.map { |item| canonical_payload(item) }
          when Time
            value.getutc.iso8601(6)
          when DateTime
            value.to_time.getutc.iso8601(6)
          else
            value
          end
        end
        private_class_method :canonical_payload
      end
    end
  end
end
