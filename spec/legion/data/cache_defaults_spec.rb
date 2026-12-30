# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'tmpdir'

RSpec.describe 'External cache defaults and registration' do
  let(:boot) do
    <<~RUBY
      require 'legion/logging'
      require 'legion/settings'
      Legion::Logging.setup(log_file: ENV.fetch('CACHE_TEST_LOG'), log_stdout: false, level: 'debug', async: false)
      Legion::Settings.load
      Legion::Settings[:cache][:connected] = nil
      require 'legion/data'
      abort 'early cache state captured' unless Legion::Settings[:data][:cache][:auto_enable] == true
      abort 'TTL default changed' unless Legion::Settings[:data][:cache][:ttl] == 60
      database = Sequel.sqlite
      Sequel::Migrator.run(database, 'lib/legion/data/migrations')
      Legion::Data::Connection.sequel = database
      Legion::Data::Models.load
      Legion::Settings[:data][:connected] = true
      model = Legion::Data::Model::Setting
      record = model.create(key: 'cache-default', value: 'initial')
    RUBY
  end

  def run_cache_script(script:, signature: 'fixed', **)
    Dir.mktmpdir('legion-data-cache-defaults') do |directory|
      environment = { 'CACHE_TEST_LOG' => File.join(directory, 'cache.log'), 'CACHE_TEST_SIGNATURE' => signature }
      _output, errors, status = Open3.capture3(environment, RbConfig.ruby, '-Ilib', '-e', boot + script)
      expect(status.success?).to be(true), errors
    end
  end

  %w[fixed rest].each do |signature|
    it "registers a cold compatible #{signature} store, connects late and preserves disconnected model reads" do
      run_cache_script(signature: signature, script: <<~RUBY)
        Legion::Data.setup_cache
        abort 'missing provider blocked reads' unless model[record.id].value == 'initial'
        module Legion
          module Cache
            @online = false
            @rows = {}
            class << self
              attr_accessor :online
              attr_reader :ttl
            end
            def self.connected?
              @online
            end
            def self.get(key)
              @online ? @rows[key] : nil
            end
            if ENV.fetch('CACHE_TEST_SIGNATURE') == 'rest'
              def self.set(key, value, *arguments)
                @ttl = arguments.fetch(0)
                return false unless @online

                @rows[key] = value
                true
              end
            else
              def self.set(key, value, ttl)
                @ttl = ttl
                return false unless @online

                @rows[key] = value
                true
              end
            end
            def self.delete(key)
              @rows.delete(key)
            end
          end
        end
        abort 'fixture unexpectedly connected' if Legion::Cache.connected?
        Legion::Data.setup_cache
        abort 'cold compatible store not configured' unless model.cache_store.equal?(Legion::Cache) && model.cache_ttl == 60
        abort 'disconnected read failed' unless model[record.id].value == 'initial'
        model.where(id: record.id).update(value: 'late')
        Legion::Cache.online = true
        abort 'late connection did not cache' unless model[record.id].value == 'late' && Legion::Cache.ttl == 60
        model.where(id: record.id).update(value: 'database')
        abort 'no actual cache hit' unless model[record.id].value == 'late'
        Legion::Cache.online = false
        abort 'disconnection served cached data' unless model[record.id].value == 'database'
        abort 'setup announced connection without proof' if File.read(ENV.fetch('CACHE_TEST_LOG')).include?('external cache connected')
        database.disconnect
      RUBY
    end
  end

  it 'warns and leaves models uncached for the released keyword-only Cache set signature' do
    run_cache_script(script: <<~RUBY)
      module Legion
        module Cache
          def self.set(key, value, ttl: nil, async: true, phi: false)
            abort 'incompatible cache write invoked'
          end
          def self.get(key)
            abort 'incompatible cache read invoked'
          end
        end
      end
      Legion::Data.setup_cache
      [Legion::Data::Model::Relationship, Legion::Data::Model::Node, model].each do |owner|
        abort 'incompatible plugin installed' if owner.plugins.any? { |plugin| plugin.name == 'Sequel::Plugins::Caching' }
      end
      abort 'model read blocked' unless model[record.id].value == 'initial'
      model.where(id: record.id).update(value: 'current')
      abort 'stale model read' unless model[record.id].value == 'current'
      abort 'Data readiness changed' unless Legion::Data.connected? && Legion::Settings[:data][:models][:loaded]
      abort 'configured default changed' unless Legion::Settings[:data][:cache][:auto_enable] == true
      messages = File.read(ENV.fetch('CACHE_TEST_LOG'))
      abort 'missing compatibility warning' unless messages.include?('external cache skipped: store.set must accept a positional TTL')
      abort 'false setup success' if messages.include?('external cache setup finished') || messages.include?('external cache connected')
      database.disconnect
    RUBY
  end

  it 'preserves explicit false through default registration and skips incompatible stores without warning' do
    run_cache_script(script: <<~RUBY)
      Legion::Settings[:data][:cache][:auto_enable] = false
      Legion::Settings.register_library(:data, Legion::Data::Settings.default)
      abort 'explicit opt-out replaced' unless Legion::Settings[:data][:cache][:auto_enable] == false
      module Legion
        module Cache
          def self.set(key, value, ttl: nil)
            abort 'disabled cache invoked'
          end
        end
      end
      Legion::Data.setup_cache
      abort 'disabled model read failed' unless model[record.id].value == 'initial'
      abort 'disabled plugin installed' if model.plugins.any? { |plugin| plugin.name == 'Sequel::Plugins::Caching' }
      abort 'disabled cache emitted warning' if File.read(ENV.fetch('CACHE_TEST_LOG')).include?('external cache skipped')
      database.disconnect
    RUBY
  end
end
