# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'

RSpec.describe Legion::Data::Local do
  let(:test_db) { 'legionio_local_test.db' }
  let(:resolved_db) { File.join(File.expand_path('~/.legionio'), test_db) }

  around do |example|
    original = Legion::Settings[:data][:local]
    begin
      Legion::Settings[:data][:local] = Marshal.load(Marshal.dump(original))
      example.run
    ensure
      Legion::Settings[:data][:local] = original
    end
  end

  before(:each) do
    described_class.reset!
  end

  after(:each) do
    described_class.shutdown
    FileUtils.rm_f(resolved_db)
    FileUtils.rm_f(test_db) # cleanup any stale relative path files
  end

  describe '.setup' do
    it 'creates a SQLite connection' do
      described_class.setup(database: test_db)
      expect(described_class.connection).to be_a(Sequel::SQLite::Database)
    end

    it 'sets connected to true' do
      described_class.setup(database: test_db)
      expect(described_class.connected?).to be true
    end

    it 'is idempotent' do
      described_class.setup(database: test_db)
      conn1 = described_class.connection
      described_class.setup(database: test_db)
      expect(described_class.connection).to equal(conn1)
    end

    it 'uses live query logging and the local timeout when the shared timeout is unset' do
      Legion::Settings.with_overlay(data: { log: true, timeout: nil, sql_log_level: 'info', local: { timeout: 847, log_warn_duration: 0.25 } }) do
        described_class.setup(database: test_db)
        expect(described_class.connection.opts).to include(timeout: 847, sql_log_level: :info, log_warn_duration: 0.25)
        expect(described_class.connection.loggers.first.tagged).to equal(described_class.log)
      end
    end

    it 'honors a shared zero timeout on the local connection' do
      Legion::Settings.with_overlay(data: { timeout: 0 }) do
        described_class.setup(database: test_db)
        expect(described_class.connection.opts[:timeout]).to eq(0)
      end
    end

    it 'initializes connection-specific settings on every pooled connection' do
      described_class.setup(database: test_db)
      connection = described_class.connection
      connection.synchronize do
        first = %w[synchronous cache_size mmap_size].map { |pragma| connection.fetch("PRAGMA #{pragma}").single_value }
        second = Thread.new do
          %w[synchronous cache_size mmap_size].map { |pragma| connection.fetch("PRAGMA #{pragma}").single_value }
        end.value

        expect(first).to eq([1, -20_000, 268_435_456])
        expect(second).to eq(first)
      end
    end

    it 'applies tuning to each disk handle, retains WAL, and picks up partial overrides on restart' do
      Legion::Settings.with_overlay(data: { local: { cache_size: -512, mmap_size: 0, synchronous: 'full' } }) do
        described_class.setup(database: test_db)
      end
      connection = described_class.connection
      connection.synchronize do |first|
        expect([first.cache_size, first.mmap_size, first.synchronous]).to eq([-512, 0, 2])
        second = Thread.new do
          %w[cache_size mmap_size synchronous].map { |pragma| connection.fetch("PRAGMA #{pragma}").single_value }
        end
        expect(second.value).to eq([-512, 0, 2])
      end
      expect(described_class.stats[:journal_mode]).to eq('wal')
      described_class.shutdown
      Legion::Settings.with_overlay(data: { local: { cache_size: 48 } }) do
        described_class.setup(database: test_db)
        described_class.connection.synchronize do |sqlite|
          expect([sqlite.cache_size, sqlite.mmap_size, sqlite.synchronous]).to eq([48, 268_435_456, 1])
        end
      end
    end

    it 'honors explicit zero settings on an in-memory SQLite handle' do
      Legion::Settings.with_overlay(data: { local: { cache_size: 0, mmap_size: 0, synchronous: 0 } }) do
        described_class.setup(database: test_db)
        Sequel.sqlite(after_connect: described_class.connection.opts.fetch(:after_connect)) do |memory|
          memory.synchronize { |sqlite| expect([sqlite.cache_size, sqlite.synchronous]).to eq([0, 0]) }
        end
      end
    end

    it 'rejects invalid pragma values before opening SQLite' do
      [[:cache_size, '1000'], [:cache_size, 2**31], [:mmap_size, -1], [:mmap_size, 2**63], [:mmap_size, 2.5],
       [:synchronous, false], [:synchronous, 'NORMAL; SELECT 1'], [:synchronous, 3]].each do |key, value|
        Legion::Settings.with_overlay(data: { local: { key => value } }) do
          expect { described_class.setup(database: test_db) }.to raise_error(ArgumentError, /data\.local\.#{key}/)
          expect(described_class.connected?).to be(false)
          expect(File.exist?(resolved_db)).to be(false)
        end
      end
    end
  end

  describe '.shutdown' do
    it 'disconnects and clears state' do
      described_class.setup(database: test_db)
      described_class.shutdown
      expect(described_class.connected?).to be false
      expect(described_class.connection).to be_nil
    end
  end

  describe '.db_path' do
    it 'returns the configured database path' do
      described_class.setup(database: test_db)
      expect(described_class.db_path).to eq(resolved_db)
    end
  end

  describe '.register_migrations' do
    it 'accumulates migration directories' do
      described_class.register_migrations(name: :memory, path: '/fake/path')
      described_class.register_migrations(name: :trust, path: '/other/path')
      expect(described_class.registered_migrations.size).to eq(2)
    end

    it 'prevents duplicate registration by name' do
      described_class.register_migrations(name: :memory, path: '/fake/path')
      described_class.register_migrations(name: :memory, path: '/fake/path')
      expect(described_class.registered_migrations.size).to eq(1)
    end
  end

  describe '.model' do
    it 'creates a Sequel::Model bound to local connection' do
      described_class.setup(database: test_db)
      described_class.connection.create_table(:test_items) do
        primary_key :id
        String :name
      end

      model_class = described_class.model(:test_items)
      model_class.create(name: 'hello')
      expect(model_class.count).to eq(1)
      expect(model_class.first.name).to eq('hello')
    end

    it 'raises when not connected' do
      expect { described_class.model(:anything) }.to raise_error(RuntimeError, /not connected/)
    end

    it 'keeps legacy model instances bound to their own local store after reconnect' do
      shared = Sequel::Model.db
      described_class.setup(database: test_db)
      first = described_class.connection
      first.create_table(:test_items) do
        primary_key :id
        String :name
      end
      original = described_class.model(:test_items)
      record = original.create(name: 'first')
      described_class.shutdown

      Dir.mktmpdir('legacy-model-', File.dirname(resolved_db)) do |directory|
        described_class.setup(database: File.join(directory, 'other.db'))
        described_class.connection.create_table(:test_items) do
          primary_key :id
          String :name
        end
        current = described_class.model(:test_items)
        current.insert(name: 'second')
        record.update(name: 'first updated')
        expect(original.db).to equal(first)
        expect(original.first.name).to eq('first updated')
        expect(current.db).to equal(described_class.connection)
        expect(current.where(name: 'second').all.map(&:name)).to eq(['second'])
        expect(Sequel::Model.db).to equal(shared)
      ensure
        described_class.shutdown
      end
    ensure
      first&.disconnect
    end
  end

  it 'keeps model scopes and writes isolated across local databases without rebinding the class' do
    described_class.setup(database: test_db)
    original = described_class.connection
    Sequel.sqlite do |other|
      [original, other].each do |database|
        database.create_table(:test_items) do
          primary_key :id
          String :name
          TrueClass :active, default: true
        end
      end
      other.add_column(:test_items, :detail, Integer)
      require 'fixtures/local/test_item'
      model = Legion::Data::Model::Local::TestItem
      first = model.on(database: original)
      second = model.on(database: other)
      expect(first.model).to equal(model)
      expect(second.model).to equal(model)
      expect(first.columns).not_to include(:detail)
      expect(second.columns).to include(:detail)

      [first, second].each_with_index.map do |items, index|
        Thread.new { items.insert(id: 1, name: "value-#{index}") }
      end.each(&:value)
      expect(first.active.first).to eq(id: 1, name: 'value-0', active: true)
      expect(second.active.first).to eq(id: 1, name: 'value-1', active: true, detail: nil)
      other.transaction(rollback: :always) do
        second.where(id: 1).update(active: false)
        expect(second.active).to be_empty
        expect(first.active.count).to eq(1)
      end
      second.insert_conflict(target: :id, update: { detail: 7 }).insert(id: 1)
      expect(second.active.get(:detail)).to eq(7)
      expect(first.where(id: 1).delete).to eq(1)
      expect(second.active.count).to eq(1)
      expect(model.db).to equal(original)
      expect { model.on(database: nil) }.to raise_error(ArgumentError, /SQLite/)
    end
  end

  describe 'migration registration and execution' do
    let(:migrations_dir) { File.join(__dir__, 'local', 'test_migrations') }

    before(:each) do
      FileUtils.mkdir_p(migrations_dir)
      File.write(File.join(migrations_dir, '20260316000001_create_test_table.rb'), <<~RUBY)
        Sequel.migration do
          change do
            create_table(:local_test_table) do
              primary_key :id
              String :value
            end
          end
        end
      RUBY
    end

    after(:each) do
      FileUtils.rm_rf(migrations_dir)
    end

    it 'runs registered migrations on setup' do
      described_class.register_migrations(name: :test, path: migrations_dir)
      described_class.setup(database: test_db)
      expect(described_class.connection.table_exists?(:local_test_table)).to be true
    end

    it 'checks the applied versions after another SQLite writer finishes the same upgrade' do
      readonly = Legion::Settings[:data][:readonly]
      Legion::Settings[:data][:readonly] = 'false'
      Legion::Data::Local.setup(database: test_db)
      Legion::Data::Local.register_migrations(name: :test, path: migrations_dir)
      File.write(File.join(migrations_dir, '20261218000002_add_revision.rb'),
                 'Sequel.migration { change { add_column :local_test_table, :revision, Integer } }')

      waiting = Queue.new
      worker = nil
      Sequel.sqlite(resolved_db) do |first|
        first.transaction(mode: :immediate) do
          worker = Thread.new do
            Legion::Data::Local.connection.synchronize do |sqlite|
              sqlite.busy_handler do |attempt|
                waiting << true if attempt.zero?
                sleep 0.001
                attempt < 3000
              end
              Legion::Data::Local.register_migrations(name: :test, path: migrations_dir)
            end
          end
          expect(waiting.pop(timeout: 5)).to be(true)
          Sequel::TimestampMigrator.new(first, migrations_dir, table: :schema_migrations_test).run
        end
        worker.value
        expect(first.schema(:local_test_table).map(&:first)).to include(:revision)
        applied = Sequel::TimestampMigrator.new(first, migrations_dir, table: :schema_migrations_test).applied_migrations
        expect(applied).to eq(%w[20260316000001_create_test_table.rb 20261218000002_add_revision.rb])
      end
      expect(Legion::Data::Local.connected?).to be(true)
    ensure
      Legion::Settings[:data][:readonly] = readonly
      worker&.join
    end

    it 'reopens a fully migrated read-only database without reserving a write lock' do
      readonly = Legion::Settings[:data][:readonly]
      Legion::Data::Local.register_migrations(name: :test, path: migrations_dir)
      Legion::Data::Local.setup(database: test_db)
      Legion::Data::Local.shutdown

      Legion::Settings[:data][:readonly] = true
      Sequel.sqlite(resolved_db) do |writer|
        writer.transaction(mode: :immediate) do
          Legion::Data::Local.setup(database: test_db)
          expect(Legion::Data::Local.connection.synchronize(&:readonly?)).to be(true)
          migrator = Sequel::TimestampMigrator.new(Legion::Data::Local.connection, migrations_dir, table: :schema_migrations_test)
          expect(migrator.applied_migrations).to eq(%w[20260316000001_create_test_table.rb])
        end
      end
    ensure
      Legion::Settings[:data][:readonly] = readonly
    end

    it 'honors disabled migrations and a later live permission change' do
      Legion::Settings[:data][:local][:migrations][:auto_migrate] = false
      described_class.register_migrations(name: :test, path: migrations_dir)
      described_class.setup(database: test_db)
      expect(described_class.connection.table_exists?(:local_test_table)).to be(false)

      Legion::Settings[:data][:local][:migrations][:auto_migrate] = true
      described_class.register_migrations(name: :test, path: migrations_dir)
      expect(described_class.connection.table_exists?(:local_test_table)).to be(true)
    end

    it 'leaves failed startup disconnected and retries pending migrations' do
      broken_migration = File.join(migrations_dir, '20260316000002_broken.rb')
      File.write(broken_migration, "Sequel.migration { change { raise 'broken migration' } }")
      described_class.register_migrations(name: :test, path: migrations_dir)

      expect { described_class.setup(database: test_db) }.to raise_error(RuntimeError, 'broken migration')
      expect(described_class.connected?).to be(false)
      expect(described_class.connection).to be_nil

      File.write(broken_migration, 'Sequel.migration { change { add_column :local_test_table, :recovered, Integer } }')
      described_class.setup(database: test_db)
      expect(described_class.connected?).to be(true)
      expect(described_class.connection.schema(:local_test_table).map(&:first)).to include(:recovered)
    end

    it 'propagates migrations registered after startup and clears readiness on failure' do
      described_class.setup(database: test_db)
      described_class.connection.create_table(:local_test_table) { primary_key :id }
      connection = described_class.connection

      expect { described_class.register_migrations(name: :test, path: migrations_dir) }.to raise_error(Sequel::DatabaseError, /already exists/)
      expect(described_class.connected?).to be(false)
      expect(described_class.connection).to be_nil
      expect(connection.pool.size).to eq(0)
    end
  end
end
