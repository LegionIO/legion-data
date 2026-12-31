# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'socket'
require 'tmpdir'
require 'securerandom'

RSpec.describe Legion::Data::ModelCache do
  before(:all) do
    @redis_directory = Dir.mktmpdir('legion-data-redis')
    reservation = TCPServer.new('127.0.0.1', 0)
    @redis_port = reservation.addr[1]
    reservation.close
    binary = ENV.fetch('PATH').split(File::PATH_SEPARATOR).map { |path| File.join(path, 'redis-server') }.find { |path| File.executable?(path) }
    raise 'redis-server is required for the model-cache integration suite' unless binary

    logfile = File.join(@redis_directory, 'redis.log')
    @redis_pid = Process.spawn(binary, '--bind', '127.0.0.1', '--port', @redis_port.to_s,
                               '--save', '', '--appendonly', 'no', '--daemonize', 'no', '--dir', @redis_directory,
                               '--logfile', logfile, out: File::NULL, err: File::NULL)
    ready = false
    100.times do
      if File.exist?(logfile) && File.read(logfile).include?('Ready to accept connections')
        ready = true
        break
      end
      if Process.waitpid(@redis_pid, Process::WNOHANG)
        @redis_pid = nil
        raise 'owned Redis child exited before readiness'
      end
      sleep 0.05
    end
    raise 'owned Redis child did not become ready' unless ready
  end

  after(:all) do
    if @redis_pid && !Process.waitpid(@redis_pid, Process::WNOHANG)
      Process.kill('TERM', @redis_pid)
      Process.wait(@redis_pid)
    end
    FileUtils.remove_entry(@redis_directory) if @redis_directory
  end

  let(:boot) do
    <<~'RUBY'
      require 'legion/logging'
      require 'legion/settings'
      require 'legion/data'
      require 'legion/cache'
      require 'logger'
      require 'stringio'
      Legion::Settings.load
      ENV.delete('LEGION_MODE')
      endpoint = "127.0.0.1:#{ENV.fetch('MODEL_REDIS_PORT')}"
      namespace = ENV.fetch('MODEL_REDIS_NAMESPACE')
      options = { driver: 'redis', server: nil, servers: [endpoint], namespace: namespace,
                  username: nil, password: nil, db: 0, cluster: nil,
                  failback_to_local: false, reconnect: { enabled: false } }
      Legion::Settings.loader.settings[:cache] = Legion::Cache::Settings.default.merge(options)
      Legion::Settings.loader.settings[:cache_local] = Legion::Cache::Settings.local.merge(enabled: false)
      Legion::Cache.setup(**options)
      abort 'wrong cache backend' unless Legion::Cache.driver_name == 'redis' && !Legion::Cache.using_memory? && !Legion::Cache.using_local?
      client_pid = Legion::Cache.client.with { |client| client.info('server')['process_id'].to_i }
      abort 'Redis is not the owned child' unless client_pid == ENV.fetch('MODEL_REDIS_PID').to_i
      database = if ENV['LEGION_DATA_ADAPTER'] == 'postgres'
                   Sequel.connect(adapter: 'postgres', host: ENV.fetch('LEGION_DATA_HOST'),
                                  port: Integer(ENV.fetch('LEGION_DATA_PORT', '5432')), user: ENV.fetch('LEGION_DATA_USER'),
                                  password: ENV.fetch('LEGION_DATA_PASSWORD', ''), database: ENV.fetch('LEGION_DATA_DATABASE'))
                 else
                   Sequel.sqlite
                 end
      Sequel::Migrator.run(database, 'lib/legion/data/migrations')
      Legion::Data::Connection.sequel = database
      Legion::Data::Models.load
      Legion::Settings[:data][:cache][:ttl] = 1
      Legion::Data.setup_cache
      queries = StringIO.new
      database.loggers << Logger.new(queries)
      relationship = Legion::Data::Model::Relationship
      node = Legion::Data::Model::Node
      setting = Legion::Data::Model::Setting
    RUBY
  end

  def run_redis_model_script(script:, **)
    environment = { 'MODEL_REDIS_PORT' => @redis_port.to_s, 'MODEL_REDIS_PID' => @redis_pid.to_s,
                    'MODEL_REDIS_NAMESPACE' => "data-model-spec-#{SecureRandom.hex(12)}" }
    _output, errors, status = Open3.capture3(environment, RbConfig.ruby, '-Ilib', '-e', boot + script)
    expect(status.success?).to be(true), errors
  end

  it 'isolates local connection metadata across hosts while preserving remote cache sharing' do
    run_redis_model_script(script: <<~'RUBY')
      require 'rspec/mocks/standalone'
      Legion::Settings[:data][:cache][:ttl] = 60
      Legion::Data.setup_cache
      original_options = database.opts
      database.synchronize do
        # Only connection identity metadata is controlled; SQL still uses
        # the owned fixture database and caching still uses actual Redis.
        [[:sqlite, nil, false], [:postgres, '127.0.0.1', false], [:postgres, 'shared-db.example', true]].each_with_index do |(adapter, host, shared), index|
          allow(database).to receive(:database_type).and_return(adapter)
          allow(database).to receive(:opts).and_return(original_options.merge(database: 'same-local-path.db', host: host))
          id = relationship.create(name: "host-scope-#{index}").id
          Legion::Settings[:client][:hostname] = 'controlled-host-a'
          first = relationship[id]
          relationship.where(id: id).update(name: 'other-host-value')
          Legion::Settings[:client][:hostname] = 'controlled-host-b'
          second = relationship[id]
          expected = shared ? first.name : 'other-host-value'
          abort 'incorrect local/remote namespace boundary' unless second.instance_of?(relationship) && second.name == expected
          abort 'native TTL changed' unless relationship.cache_ttl == 60
          relationship.where(id: id).delete
        end
      end
      Legion::Cache.shutdown
      database.disconnect
    RUBY
  end

  it 'treats legacy strings and malformed typed rows as visible misses' do
    run_redis_model_script(script: <<~'RUBY')
      id = relationship.create(name: 'controlled-row').id
      legacy_key = relationship.cache_key(id)
      Legion::Cache.set(legacy_key, 'legacy-model-string', ttl: 60, async: false)
      first = relationship[id]
      physical_key = Legion::Cache.client.with do |client|
        client.scan_each(match: "#{namespace}:#{Legion::Data::ModelCache::FORMAT}:*#{legacy_key}").first
      end
      abort 'typed cache row was not written' unless physical_key
      logical_key = physical_key.delete_prefix("#{namespace}:")
      payload = Legion::Cache.get(logical_key)
      abort 'legacy entry was consumed' unless Legion::Cache.get(legacy_key) == 'legacy-model-string'
      id_index = relationship.db_schema.keys.index(:id)
      name_index = relationship.db_schema.keys.index(:name)
      active_index = relationship.db_schema.keys.index(:active)
      created_index = relationship.db_schema.keys.index(:created)
      mutations = [
        ->(_copy) { 'old-string' },
        ->(copy) { copy[1] = 'Unregistered::Class'; copy },
        ->(copy) { copy[2] = 'wrong-key'; copy },
        ->(copy) { copy[3] = []; copy },
        ->(copy) { copy[4][id_index] = ['null']; copy },
        ->(copy) { copy[4][id_index] = ['string', 'UTF-8', [id.to_s].pack('m0')]; copy },
        ->(copy) { copy[4][active_index] = ['scalar', 1]; copy },
        ->(copy) { copy[4][created_index] = ['string', 'UTF-8', ['not-a-time'].pack('m0')]; copy },
        ->(copy) { copy[4][name_index] = ['string', 'UTF-8', ["\xFF".b].pack('m0')]; copy }
      ]
      mutations.each do |mutation|
        copy = Legion::JSON.load(Legion::JSON.dump(payload))
        Legion::Cache.set(logical_key, mutation.call(copy), ttl: 60, async: false)
        row = relationship[id]
        abort 'invalid cache entry reached consumer' unless row.instance_of?(relationship) && row.values == first.values
      end
      relationship.where(id: id).delete
      Legion::Cache.shutdown
      database.disconnect
    RUBY
  end

  it 'returns persisted named models and exact values after Redis hits, expiry, updates and deletion' do
    run_redis_model_script(script: <<~'RUBY')
      fixtures = [
        [relationship, { name: 'synthetic-relationship', options: '{"x":1}' }, :name],
        [node, { name: 'synthetic-node', metrics: '{"load":0.1}', hosted_worker_ids: '[]' }, :status],
        [setting, { key: 'synthetic-key', value: 'original', encrypted: false }, :value]
      ]
      fixtures.each do |owner, attributes, field|
        id = owner.create(**attributes, created: Time.utc(2026, 12, 30, 12, 0, 0, 123456)).id
        queries.truncate(0)
        queries.rewind
        cold = owner[id]
        hot = owner[id]
        abort 'cached value lost model identity' unless hot.instance_of?(owner) && hot.values.is_a?(Hash) && !hot.new?
        abort 'cached values changed' unless hot.values == cold.values
        abort 'timestamp type or precision changed' unless hot.created.class == cold.created.class && hot.created.nsec == cold.created.nsec
        abort 'API values shape changed' unless Legion::JSON.load(Legion::JSON.dump(hot.values)).is_a?(Hash)
        selects = -> { queries.string.scan(/SELECT .*FROM .#{owner.table_name}./i).size }
        abort 'second read queried the model table' unless selects.call == 1
        expected = cold.values[field].dup
        hot.values[field].replace('local-only mutation')
        abort 'cached mutable values leaked between instances' unless owner[id].values[field] == expected
        sleep 1.15
        expired = owner[id]
        abort 'expiry lost class or values' unless expired.instance_of?(owner) && expired.values == cold.values && selects.call == 2
        expired.update({ field => 'updated' })
        changed = owner[id]
        abort 'update invalidation failed' unless changed.instance_of?(owner) && changed.values[field] == 'updated' && selects.call == 3
        changed.delete
        abort 'deleted row remained cached' unless owner[id].nil?
      end
      Legion::Cache.set('ordinary-hash', { ok: true }, ttl: 60, async: false)
      Legion::Cache.set('ordinary-string', '{"already":"json"}', ttl: 60, async: false)
      abort 'generic Cache hash changed' unless Legion::Cache.get('ordinary-hash') == { ok: true }
      abort 'generic Cache string changed' unless Legion::Cache.get('ordinary-string') == '{"already":"json"}'
      Legion::Cache.shutdown
      database.disconnect
    RUBY
  end
end
