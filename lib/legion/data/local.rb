# frozen_string_literal: true

require 'fileutils'
require 'legion/logging/helper'
require 'legion/data/settings'
require 'legion/data/connection'
require 'legion/data/models/local'

require 'sequel'
require 'sequel/extensions/migration'

module Legion
  module Data
    module Local
      class << self
        include Legion::Logging::Helper

        attr_reader :connection, :db_path

        def setup(database: nil, **)
          return if @connected

          data = Legion::Settings[:data]
          local = data[:local]
          db_file = database_path(database: database || local[:database])
          @db_path = db_file

          cache_size = local[:cache_size]
          mmap_size = local[:mmap_size]
          synchronous = local[:synchronous]
          validate_pragmas!(cache_size: cache_size, mmap_size: mmap_size, synchronous: synchronous)

          sqlite_defaults = Legion::Data::Connection::ADAPTER_DEFAULTS[:sqlite]
          opts = { adapter: :sqlite, database: db_file }
          Legion::Data::Connection::ADAPTER_KEYS[:sqlite].each do |key|
            opts[key] = data[key].nil? ? sqlite_defaults[key] : data[key]
          end
          opts[:timeout] = local[:timeout] if data[:timeout].nil?
          opts[:after_connect] = proc do |connection|
            Legion::Data::Connection.configure_sqlite_busy_handler(connection: connection, timeout: opts[:timeout])
            connection.synchronous = synchronous
            connection.cache_size = cache_size
            connection.mmap_size = mmap_size
          end

          if local[:query_log]
            log_path = File.join(Legion::Data::Connection::QUERY_LOG_DIR, 'data-local-query.log')
            @query_file_logger = Legion::Data::Connection::QueryFileLogger.new(log_path)
            opts[:logger]          = @query_file_logger
            opts[:sql_log_level]   = :debug
          elsif data[:log]
            opts[:logger] = Legion::Data::Connection::SlowQueryLogger.new(log)
            opts[:sql_log_level] = local.fetch(:sql_log_level, data[:sql_log_level]).to_sym
            opts[:log_warn_duration] = local.fetch(:log_warn_duration, data[:log_warn_duration])
          end

          @connection = ::Sequel.connect(opts)
          @connection.run('PRAGMA journal_mode=WAL')
          run_migrations
          @connected = true
          log.info "Legion::Data::Local connected to #{db_file} (WAL mode, #{opts[:timeout]}ms busy timeout, " \
                   "cache_size=#{cache_size} mmap_size=#{mmap_size} synchronous=#{synchronous})"
        rescue StandardError, LoadError => e
          shutdown
          handle_exception(e, level: :error, handled: false, operation: :local_setup, database: db_file)
          raise
        end

        def shutdown(**)
          @connection&.disconnect
          @query_file_logger&.close
          @query_file_logger = nil
          @connection = nil
          @connected = false
        end

        def connected?(**)
          @connected == true
        end

        def register_migrations(name:, path:, **)
          @registered_migrations ||= {}
          @registered_migrations[name] = path
          run_single_migration(name: name, path: path) if connected?
        rescue StandardError, LoadError => e
          shutdown
          handle_exception(e, level: :error, handled: false, operation: :register_migrations, name: name, path: path)
          raise
        end

        def registered_migrations(**)
          @registered_migrations || {}
        end

        def model(table_name)
          raise 'Legion::Data::Local not connected' unless connected?

          ::Sequel::Model(connection).Model(table_name)
        end

        def stats(**)
          return { connected: false } unless connected?

          stats = {
            connected:             true,
            adapter:               :sqlite,
            path:                  @db_path,
            query_log:             Legion::Settings[:data][:local][:query_log],
            query_log_path:        @query_file_logger&.path,
            registered_migrations: registered_migrations.keys
          }

          stats[:file_size] = File.size(@db_path) if @db_path && File.exist?(@db_path)

          %w[page_size page_count freelist_count journal_mode
             wal_autocheckpoint cache_size busy_timeout mmap_size].each do |pragma|
            val = begin
              @connection.fetch("PRAGMA #{pragma}").single_value
            rescue Sequel::Error => e
              handle_exception(e, level: :warn, handled: true, operation: :local_stats_pragma, pragma: pragma)
              nil
            end
            stats[pragma.to_sym] = val unless val.nil?
          end

          stats[:database_size_bytes] = stats[:page_size].to_i * stats[:page_count].to_i if stats[:page_size] && stats[:page_count]

          stats
        rescue Sequel::Error, IOError, SystemCallError => e
          handle_exception(e, level: :warn, handled: true, operation: :local_stats, database: @db_path)
          { connected: connected?, error: e.message }
        end

        def reset!(**)
          @connection = nil
          @connected = false
          @db_path = nil
          @registered_migrations = nil
        end

        private

        def database_path(database:, **)
          return database if File.absolute_path?(database)

          base_dir = File.expand_path('~/.legionio')
          FileUtils.mkdir_p(base_dir)
          File.join(base_dir, database)
        end

        def validate_pragmas!(cache_size:, mmap_size:, synchronous:, **)
          unless cache_size.is_a?(Integer) && cache_size.between?(-(2**31), (2**31) - 1)
            raise ArgumentError, 'data.local.cache_size must be a signed 32-bit integer'
          end
          unless mmap_size.is_a?(Integer) && mmap_size.between?(0, (2**63) - 1)
            raise ArgumentError, 'data.local.mmap_size must be a non-negative 64-bit byte count'
          end
          return if synchronous.is_a?(String) && %w[OFF NORMAL FULL].include?(synchronous.upcase)
          return if synchronous.is_a?(Integer) && synchronous.between?(0, 2)

          raise ArgumentError, 'data.local.synchronous must be OFF, NORMAL, FULL, 0, 1, or 2'
        end

        def run_migrations
          return unless Legion::Settings[:data][:local][:migrations][:auto_migrate]

          registered_migrations.each do |name, path|
            run_single_migration(name: name, path: path)
          end
        end

        def run_single_migration(name:, path:, **)
          return unless Legion::Settings[:data][:local][:migrations][:auto_migrate]
          return unless File.directory?(path)

          table = :"schema_migrations_#{name}"
          # TimestampMigrator chooses pending files during construction. Acquire
          # SQLite's writer reservation before that read, including on late
          # registrations, so two agents cannot plan the same schema change.
          # Check the open handle because Sequel also accepts string booleans.
          @connection.synchronize do |sqlite|
            @connection.transaction(mode: sqlite.readonly? ? :deferred : :immediate) do
              ::Sequel::TimestampMigrator.new(@connection, path, table: table).run
            end
          end
        rescue StandardError, LoadError => e
          handle_exception(e, level: :error, handled: false, operation: :local_migration, name: name, path: path)
          raise
        end
      end
    end
  end
end
