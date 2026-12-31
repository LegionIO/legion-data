# frozen_string_literal: true

require 'spec_helper'
require 'open3'

RSpec.describe Legion::Data, 'static cache startup' do
  let(:cache) { Legion::Settings[:data][:cache] }

  around do |example|
    previous = cache.dup
    begin
      example.run
    ensure
      cache.replace(previous)
    end
  end

  it 'keeps an operational cache setup failure from blocking normal named-model queries' do
    extension = nil
    extension = Legion::Data::Model::Extension.create(name: 'cache-boundary')
    cache[:static_cache] = true
    expect(Legion::Data::Model::Extension).to receive(:extend).and_raise(IOError, 'optional cache unavailable')
    expect(described_class).to receive(:handle_exception).with(an_instance_of(IOError), hash_including(operation: :setup_cache))

    expect { described_class.setup_cache }.not_to raise_error
    expect(Legion::Data::Model::Extension[extension.id].name).to eq('cache-boundary')
  ensure
    extension&.delete
  end

  it 'propagates programming errors during cache installation' do
    cache[:static_cache] = true
    expect(Legion::Data::Model::Extension).to receive(:extend).and_raise(NoMethodError, 'invalid cache implementation')
    expect { described_class.setup_cache }.to raise_error(NoMethodError, 'invalid cache implementation')
  end

  it 'continues setting up the remaining external caches after a provider failure' do
    cache[:static_cache] = false
    cache[:auto_enable] = true
    cache[:ttl] = 47
    stub_const('Legion::Cache', Module.new)
    allow(Legion::Cache).to receive(:set)
    expect(Legion::Data::Model::Relationship).to receive(:plugin).and_raise(IOError, 'provider unavailable')
    expect(described_class).to receive(:handle_exception).with(an_instance_of(IOError), hash_including(operation: :setup_external_cache))
    expect(Legion::Data::Model::Node).to receive(:plugin).with(:caching, an_instance_of(Legion::Data::ModelCache), ttl: 47)
    expect(Legion::Data::Model::Setting).to receive(:plugin).with(:caching, an_instance_of(Legion::Data::ModelCache), ttl: cache[:ttl])
    described_class.setup_cache
  end

  it 'keeps uncached associations usable after a failed first read and preserves a good snapshot on refresh failure' do
    # Sequel installs the plugin permanently on each class. Keep the real
    # named models in a fresh process so later specs can still write to them.
    script = <<~'RUBY'
      require 'legion/settings'
      require 'legion/data'
      require 'logger'
      require 'stringio'

      Legion::Settings.load
      database = Sequel.sqlite
      Sequel::Migrator.run(database, 'lib/legion/data/migrations')
      Legion::Data::Connection.sequel = database
      Legion::Data::Models.load
      Legion::Settings[:data][:cache][:static_cache] = true
      extension = Legion::Data::Model::Extension.create(name: 'scheduled')
      runner = Legion::Data::Model::Runner.create(name: 'tasks', extension_id: extension.id)
      functions = Legion::Data::Model::Function
      id = functions.create(name: 'first', runner_id: runner.id).id

      database.rename_table(:functions, :unavailable_functions)
      Legion::Data.setup_cache
      database.rename_table(:unavailable_functions, :functions)
      abort 'broken scheduler lookup' unless functions[id].runner.extension.name == extension.name
      abort 'broken collection lookup' unless functions.all.map(&:id) == [id] && functions.count == 1
      abort 'unrelated caches unavailable' unless Legion::Data::Model::Runner[runner.id].frozen?

      queries = StringIO.new
      database.loggers << Logger.new(queries)
      Legion::Data.reload_static_cache
      cached = functions[id]
      abort 'did not warm on retry' unless cached.frozen? && functions[id].equal?(cached)
      abort 'duplicate initial read' unless queries.string.scan(/SELECT \* FROM .functions./i).size == 1

      database.rename_table(:functions, :unavailable_functions)
      Legion::Data.setup_cache
      abort 'prior snapshot lost' unless functions[id].equal?(cached) && functions.first.equal?(cached)
      database.rename_table(:unavailable_functions, :functions)
      functions.where(id: id).update(name: 'second')
      Legion::Data.reload_static_cache
      abort 'stale snapshot' unless functions[id].name == 'second'
      database.disconnect
    RUBY
    _output, errors, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script)
    expect(status.success?).to be(true), errors
  end

  it 'applies live TTL overrides through native Sequel configuration for all external-cache models' do
    script = <<~'RUBY'
      require 'legion/settings'
      require 'legion/data'

      module Legion
        module Cache
          def self.set(*)
          end
        end
      end

      Legion::Settings.load
      database = Sequel.sqlite
      Sequel::Migrator.run(database, 'lib/legion/data/migrations')
      Legion::Data::Connection.sequel = database
      Legion::Data::Models.load
      models = [Legion::Data::Model::Relationship, Legion::Data::Model::Node, Legion::Data::Model::Setting]
      [[47, 47], [0, 0], [false, 3600], [nil, 3600], [19, 19]].each do |configured, expected|
        Legion::Settings[:data][:cache][:ttl] = configured
        Legion::Data.setup_external_cache
        models.each do |model|
          abort "incorrect native TTL on #{model}" unless model.cache_ttl == expected
        end
      end
      database.disconnect
    RUBY
    _output, errors, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script)
    expect(status.success?).to be(true), errors
  end

  it 'uses one native cache reload per dataset change and recovers after a required binding failure' do
    script = <<~'RUBY'
      require 'legion/settings'
      require 'legion/data'
      require 'logger'
      require 'stringio'

      Legion::Settings.load
      databases = [Sequel.sqlite, Sequel.sqlite]
      databases.each { |database| Sequel::Migrator.run(database, 'lib/legion/data/migrations') }
      records = databases.map.with_index do |database, index|
        Legion::Data::Connection.sequel = database
        Legion::Data::Models.load
        extension = Legion::Data::Model::Extension.create(name: "store-#{index}")
        runner = Legion::Data::Model::Runner.create(name: 'tasks', extension_id: extension.id)
        Legion::Data::Model::Function.create(name: "function-#{index}", runner_id: runner.id).id
      end
      abort 'fixture IDs differ' unless records.uniq.size == 1
      Legion::Settings[:data][:cache][:static_cache] = true
      Legion::Data.setup_cache
      functions = Legion::Data::Model::Function
      abort 'wrong first snapshot' unless functions[records.first].runner.extension.name == 'store-1'

      queries = StringIO.new
      databases.first.loggers << Logger.new(queries)
      Legion::Data::Connection.sequel = databases.first
      Legion::Data::Models.load
      abort 'old snapshot after bind' unless functions[records.first].runner.extension.name == 'store-0'
      %w[extensions runners functions].each do |table|
        abort "duplicate native reload for #{table}" unless queries.string.scan(/SELECT \* FROM .#{table}./i).size == 1
      end

      failed_queries = StringIO.new
      databases.last.loggers << Logger.new(failed_queries)
      # Keep Sequel's already loaded schema metadata so the actual failure
      # occurs in native static-cache warmup after the dataset changes.
      databases.last.run('ALTER TABLE extensions RENAME TO unavailable_extensions')
      Legion::Data::Connection.sequel = databases.last
      begin
        Legion::Data::Models.load
        abort 'failed native warmup was accepted'
      rescue Sequel::DatabaseError
        abort 'old snapshot advertised as healthy replacement' if Legion::Settings[:data][:models][:loaded]
        abort 'did not exercise native bulk read' unless failed_queries.string.match?(/SELECT \* FROM .extensions.\s*$/)
      end
      databases.last.run('ALTER TABLE unavailable_extensions RENAME TO extensions')
      Legion::Data::Models.load
      abort 'native warmup retry retained old rows' unless functions[records.last].runner.extension.name == 'store-1'

      incomplete = Sequel.sqlite
      Legion::Data::Connection.sequel = incomplete
      begin
        Legion::Data::Models.load
        abort 'missing schema was accepted'
      rescue Sequel::DatabaseError
        abort 'failed binding reported ready' if Legion::Settings[:data][:models][:loaded]
      end
      Legion::Data::Connection.sequel = databases.last
      Legion::Data::Models.load
      abort 'did not recover binding' unless functions[records.last].runner.extension.name == 'store-1'
      abort 'recovery left models unavailable' unless Legion::Settings[:data][:models][:loaded]
      (databases + [incomplete]).each(&:disconnect)
    RUBY
    _output, errors, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script)
    expect(status.success?).to be(true), errors
  end
end
