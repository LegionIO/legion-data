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
        extend Legion::Logging::Helper

        TERMINAL_STATUSES = (Legion::Data::Task::Status::TERMINAL_STATUSES +
                             Legion::Data::Task::Status::LEGACY_TERMINAL_STATUSES).freeze

        BOUND_GRAPH_FIELDS = {
          chain:         %i[id name active],
          relationships: %i[id trigger_id action_id name status relationship_type options delay chain_id debug allow_new_chains
                            conditions transformation active engine],
          functions:     %i[id name description active runner_id args remote_invocable component_type definition tenant_id],
          runners:       %i[id extension_id name namespace active queue uri routing_key tenant_id],
          extensions:    %i[id active name namespace exchange uri schema_version tenant_id]
        }.transform_values(&:freeze).freeze
        BOUND_TASK_FIELDS = %i[id function_id status payload function_args results tenant_id cancelled_at parent_id master_id relationship_id depth].freeze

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

        def self.create_bound(values:, bound_submission_key:, expected_graph:, expected_parent: nil, **)
          failure = { success: false, created: false, reason: :unavailable }
          return failure unless bound_storage_supported? && bound_key?(bound_submission_key) && bound_values?(values)

          graph = bound_graph_condition(expected_graph)
          return failure unless graph && bound_creation_consistent?(values, expected_graph, expected_parent)

          existing = bound_existing(bound_submission_key)
          return { success: true, created: false, task: existing } if existing

          condition = graph
          condition &= bound_task_scope(expected_parent, :bound_parent).exists if expected_parent
          stored = values.merge(bound_submission_key: bound_submission_key)
          source = db.select(*stored.map { |column, value| Sequel.as(value, column) }).where(condition)
          inserted = dataset.naked.insert_select(stored.keys, source)
          return { success: true, created: true, task: inserted } if inserted.is_a?(Hash)
          return failure if inserted.nil?

          existing = bound_existing(bound_submission_key)
          return { success: true, created: false, task: existing } if existing

          { success: false, created: false, reason: :precondition_failed }
        rescue Sequel::UniqueConstraintViolation => e
          existing = bound_existing(bound_submission_key)
          handle_exception(e, level: existing ? :warn : :error, handled: !existing.nil?, operation: :create_bound_unique)
          raise unless existing

          { success: true, created: false, task: existing }
        end

        def self.update_bound(expected_task:, values:, expected_graph:, expected_parent: nil, bound_submission_key: nil, **)
          id = expected_task[:id] if expected_task.is_a?(Hash)
          failure = { success: false, changed: false, task_id: id, reason: :unavailable }
          return failure unless bound_storage_supported? && bound_task_snapshot?(expected_task)
          return failure unless bound_update_values?(values, bound_submission_key: bound_submission_key)

          graph = bound_graph_condition(expected_graph)
          return failure unless graph && expected_graph[:functions].any? { |row| row[:id] == expected_task[:function_id] }

          return failure unless bound_update_parent?(expected_task, expected_parent)

          scope = bound_update_scope(expected_task, graph, expected_parent, bound_submission_key)
          stored = bound_submission_key.nil? ? values : values.merge(bound_submission_key: bound_submission_key)
          changed = scope.update(stored)
          return { success: true, changed: true, task_id: id } if changed == 1

          { success: false, changed: false, task_id: id, reason: :precondition_failed }
        rescue Sequel::UniqueConstraintViolation => e
          raise unless bound_collision?(bound_submission_key)

          handle_exception(e, level: :warn, handled: true, operation: :update_bound_unique)
          { success: false, changed: false, task_id: id, reason: :precondition_failed }
        end

        def self.update_matching(expected_task:, values:, **)
          id = expected_task[:id] if expected_task.is_a?(Hash)
          failure = { success: false, changed: false, task_id: id, reason: :unavailable }
          return failure unless matching_storage_supported? && bound_task_snapshot?(expected_task) && matching_update_values?(values)

          changed = dataset.naked.where(bound_row_condition(table_name, expected_task)).update(values)
          return { success: true, changed: true, task_id: id } if changed == 1

          { success: false, changed: false, task_id: id, reason: :precondition_failed }
        end

        class << self
          private

          def matching_storage_supported?(**)
            %i[sqlite postgres].include?(db.database_type) && !db.in_transaction? &&
              table_name == :tasks && bound_source_supported?(dataset)
          end

          def matching_update_values?(values, **)
            values.instance_of?(Hash) && !values.empty? &&
              (values.keys - %i[status payload function_args results cancelled_at]).empty? &&
              bound_values?(values, required: [])
          end

          def bound_storage_supported?(**)
            return false unless %i[sqlite postgres].include?(db.database_type)
            return false if db.in_transaction?
            return false unless dataset.supports_insert_select?
            return false unless bound_source_supported?(dataset)

            task_schema = db.schema(table_name).to_h
            archive_schema = db.schema(:tasks_archive).to_h
            index = db.indexes(table_name)[:idx_tasks_bound_submission_key]
            task_schema.key?(:bound_submission_key) && archive_schema.key?(:bound_submission_key) &&
              index && index[:unique] && index[:columns] == [:bound_submission_key]
          end

          def bound_key?(key, **)
            key.instance_of?(String) && key.valid_encoding? && !key.strip.empty? && key.bytesize <= 64
          end

          def bound_values?(values, required: %i[function_id status payload function_args tenant_id], **)
            return false unless values.instance_of?(Hash) && (required - values.keys).empty?
            return false if values.keys.intersect?(%i[id bound_submission_key])

            schema = db.schema(table_name).to_h
            values.all? { |column, value| schema.key?(column) && bound_scalar?(value, schema[column], column) }
          end

          def bound_update_values?(values, bound_submission_key: nil, **)
            values.instance_of?(Hash) && !values.empty? && (values.keys - %i[status payload]).empty? &&
              bound_values?(values, required: []) && (bound_submission_key.nil? || bound_key?(bound_submission_key))
          end

          def bound_scalar?(value, definition, column, **)
            return definition[:allow_null] != false if value.nil?

            case definition[:type]
            when :integer
              value.instance_of?(Integer) || (column == :delay && db.database_type == :sqlite && value.instance_of?(Float) && value.finite?)
            when :float, :decimal
              bound_finite_number?(value)
            when :boolean then value.equal?(true) || value.equal?(false)
            when :string then value.instance_of?(String) && value.valid_encoding?
            when :datetime then value.is_a?(Time) || value.is_a?(DateTime)
            else false
            end
          end

          def bound_finite_number?(value, **)
            value.instance_of?(Integer) || (value.instance_of?(Float) && value.finite?)
          end

          def bound_graph_specs(graph, **)
            [[Legion::Data::Model::Chain, :chain, [graph[:chain]]],
             [Legion::Data::Model::Relationship, :relationships, graph[:relationships]],
             [Legion::Data::Model::Function, :functions, graph[:functions]],
             [Legion::Data::Model::Runner, :runners, graph[:runners]],
             [Legion::Data::Model::Extension, :extensions, graph[:extensions]]]
          end

          def bound_graph_condition(graph, **)
            return unless graph.instance_of?(Hash) && graph.keys.all?(Symbol)
            return unless graph.keys.sort == (BOUND_GRAPH_FIELDS.keys + [:root_function_id]).sort
            return unless graph[:root_function_id].instance_of?(Integer) && graph[:root_function_id].positive?

            specs = bound_graph_specs(graph)
            return unless specs.all? { |model, key, rows| bound_graph_rows?(model, key, rows) }
            return unless bound_graph_links?(graph)

            conditions = specs.map do |model, key, rows|
              scope = db.dataset.clone(model.dataset.naked.opts)
              scope = if key == :relationships
                        scope.where(chain_id: graph[:chain][:id])
                      else
                        scope.where(id: rows.map { |row| row[:id] })
                      end
              bound_closed_rows(scope, model.table_name, rows)
            end
            Sequel.&(*conditions)
          end

          def bound_graph_rows?(model, key, rows, **)
            fields = BOUND_GRAPH_FIELDS[key]
            return false unless rows.instance_of?(Array)
            return false unless bound_source_supported?(model.dataset)

            schema = db.schema(model.table_name, reload: true).to_h
            ignored = %i[created updated]
            ignored += %i[embedding embedding_vector] if key == :functions
            return false unless (schema.keys - ignored).sort == fields.sort

            rows.all? do |row|
              row.instance_of?(Hash) && row.keys.all?(Symbol) && row.keys.sort == fields.sort && row[:id].instance_of?(Integer) && row[:id].positive? &&
                row.all? { |column, value| bound_scalar?(value, schema[column], column) }
            end && rows.map { |row| row[:id] }.uniq.length == rows.length
          end

          def bound_source_supported?(source, **)
            constrained = %i[where having group order limit offset join select distinct with compounds sql]
            return false unless constrained.none? { |option| source.opts[option] }
            return false unless [nil, :default].include?(source.opts[:server]) && source.opts[:from]&.length == 1

            physical = source.first_source_table
            case physical
            when Symbol, Sequel::SQL::Identifier, Sequel::SQL::QualifiedIdentifier
              physical == source.first_source_alias
            else false
            end
          end

          def bound_update_parent?(task, parent, **)
            return parent.nil? unless task[:parent_id]

            bound_task_snapshot?(parent) && task[:parent_id] == parent[:id]
          end

          def bound_update_scope(task, graph, parent, key, **)
            scope = dataset.naked.where(bound_row_condition(table_name, task)).where(graph)
            scope = key.nil? ? scope.exclude(bound_submission_key: nil) : scope.where(bound_submission_key: nil)
            parent ? scope.where(bound_task_scope(parent, :bound_parent).exists) : scope
          end

          def bound_collision?(key, **)
            key && bound_existing(key)
          end

          def bound_graph_links?(graph, **)
            relationships = graph[:relationships]
            return false unless relationships.all? { |row| row[:chain_id] == graph[:chain][:id] }

            expected = ([graph[:root_function_id]] + relationships.flat_map { |row| row.values_at(:trigger_id, :action_id) }).compact.uniq.sort
            return false unless graph[:functions].map { |row| row[:id] }.sort == expected
            return false unless graph[:runners].map { |row| row[:id] }.sort == graph[:functions].map { |row| row[:runner_id] }.uniq.sort

            graph[:extensions].map { |row| row[:id] }.sort == graph[:runners].map { |row| row[:extension_id] }.uniq.sort
          end

          def bound_closed_rows(scope, table, rows, **)
            return Sequel.~(scope.exists) if rows.empty?

            matches = Sequel.|(*rows.map { |row| bound_row_condition(table, row) })
            count = scope.select(Sequel.function(:count, Sequel[table][:id]))
            Sequel.&(Sequel.expr(count => rows.length), Sequel.~(scope.where(Sequel.~(matches)).exists))
          end

          def bound_row_condition(table, row, **)
            Sequel.&(*row.map do |column, value|
              identifier = Sequel[table][column]
              comparison = if value.instance_of?(String)
                             if db.database_type == :postgres
                               Sequel.expr(Sequel.function(:convert_to, identifier, 'UTF8') =>
                                                                                               Sequel.function(:convert_to, Sequel.cast(value, :text), 'UTF8'))
                             else
                               Sequel.expr(Sequel.cast(identifier, :blob) => Sequel.cast(value, :blob))
                             end
                           else
                             Sequel.expr(identifier => value)
                           end
              Sequel.function(:coalesce, comparison, false)
            end)
          end

          def bound_task_snapshot?(row, **)
            return false unless row.instance_of?(Hash) && (BOUND_TASK_FIELDS - row.keys).empty?

            schema = db.schema(table_name).to_h
            row[:id].instance_of?(Integer) && row[:id].positive? &&
              row.all? { |column, value| schema.key?(column) && bound_scalar?(value, schema[column], column) }
          end

          def bound_task_scope(row, name, **)
            dataset.naked.from(Sequel.as(table_name, name)).where(bound_row_condition(name, row))
          end

          def bound_creation_consistent?(values, graph, parent, **)
            return false unless values[:function_id].instance_of?(Integer)
            return values[:function_id] == graph[:root_function_id] && values[:relationship_id].nil? if parent.nil? && values[:parent_id].nil?
            return false unless bound_task_snapshot?(parent) && values[:parent_id] == parent[:id]

            edge = graph[:relationships].find { |row| row[:id] == values[:relationship_id] }
            edge && edge[:trigger_id] == parent[:function_id] && edge[:action_id] == values[:function_id] &&
              values[:tenant_id] == parent[:tenant_id] && values[:master_id] == (parent[:master_id] || parent[:id]) &&
              values[:depth] == parent[:depth] + 1
          end

          def bound_existing(key, **)
            dataset.naked.where(bound_submission_key: key)
                   .where(bound_row_condition(table_name, { bound_submission_key: key })).first
          end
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
