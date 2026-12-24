# frozen_string_literal: true

require 'spec_helper'
require 'open3'

RSpec.describe Legion::Data, 'static cache startup' do
  it 'propagates a failure after the initial query when installing the cache' do
    cache = Legion::Settings[:data][:cache]
    previous = cache.dup
    cache[:static_cache] = true
    expect(Legion::Data::Model::Extension).to receive(:extend).and_raise(Sequel::DatabaseError, 'installation failed')
    expect { described_class.setup_cache }.to raise_error(Sequel::DatabaseError, 'installation failed')
  ensure
    cache.replace(previous)
  end

  it 'continues setting up the remaining external caches after a provider failure' do
    cache = Legion::Settings[:data][:cache]
    previous = cache.dup
    cache[:static_cache] = false
    cache[:auto_enable] = true
    stub_const('Legion::Cache', Module.new)
    expect(Legion::Data::Model::Relationship).to receive(:plugin).and_raise(IOError, 'provider unavailable')
    expect(described_class).to receive(:handle_exception).with(an_instance_of(IOError), hash_including(operation: :setup_external_cache))
    expect(Legion::Data::Model::Node).to receive(:plugin).with(:caching, Legion::Cache, ttl: 10)
    expect(Legion::Data::Model::Setting).to receive(:plugin).with(:caching, Legion::Cache, ttl: cache[:ttl])
    described_class.setup_cache
  ensure
    cache.replace(previous)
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
end
