# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

RSpec.describe Legion::Data do
  around do |example|
    original = Legion::Data::Connection.sequel
    settings = Legion::Settings[:data].dup
    begin
      Legion::Data::Connection.sequel = nil
      Legion::Settings[:data][:connected] = false
      example.run
    ensure
      Legion::Data::Connection.shutdown
      Legion::Data::Connection.sequel = original
      Legion::Settings[:data].replace(settings)
      Legion::Data::Models.load
    end
  end

  it 'has a version number' do
    expect(Legion::Data::VERSION).to be_a String
  end

  it 'can init' do
    expect { Legion::Data.setup }.not_to raise_exception
    expect(Legion::Settings[:data][:connected]).to eq true
  end

  describe '.shutdown' do
    it 'should update Legion::Settings connection status' do
      Legion::Data::Connection.setup
      Legion::Data.shutdown
      expect(Legion::Settings[:data][:connected]).to eq false
    end
  end

  it '.setup_cache' do
    expect(Legion::Settings[:data][:cache][:connected]).to eq false
    expect(Legion::Data.setup_cache).to eq nil
    expect(Legion::Settings[:data][:cache][:connected]).to eq false
  end

  describe 'Lite SQLite initialization' do
    around do |example|
      adapter = Legion::Data::Connection.instance_variable_get(:@adapter)
      Dir.mktmpdir('legion-data-lite') do |dir|
        settings = Legion::Settings[:data]
        settings.merge!(adapter: 'sqlite', creds: { database: File.join(dir, 'shared.db') },
                        migrations: settings[:migrations].merge(ran: false, auto_migrate: true),
                        models: settings[:models].merge(loaded: false, autoload: true),
                        local: settings[:local].merge(database: File.join(dir, 'local.db')))
        example.run
      ensure
        Legion::Data::Connection.shutdown
        Legion::Data::Connection.instance_variable_set(:@adapter, adapter)
      end
    end

    before do
      # The standalone gem does not depend on the daemon that supplies Legion::Mode.
      stub_const('Legion::Mode', Module.new do
        def self.current = :lite
        def self.infra? = false
      end)
    end

    it 'creates the schema before loading models and reports readiness on an empty database' do
      expect(Legion::Mode.current).to eq(:lite)
      expect(Legion::Mode.infra?).to be(false)
      expect(File).not_to exist(Legion::Settings[:data][:creds][:database])

      described_class.setup_global

      expect(described_class.connected?).to be(true)
      expect(Legion::Settings[:data][:migrations][:ran]).to be(true)
      expect(Legion::Settings[:data][:models][:loaded]).to be(true)
      expect(described_class.connection.table_exists?(Legion::Data::Model::Extension.table_name)).to be(true)
    end

    it 'respects disabled automatic migrations even on a fresh file' do
      Legion::Settings[:data][:migrations][:auto_migrate] = false
      described_class.connection_setup
      described_class.migrate
      expect(described_class.connection.tables).to be_empty
    end

    it 'does not migrate a populated SQLite database outside infrastructure mode' do
      described_class.connection_setup
      described_class.connection.create_table(:existing) { primary_key :id }
      described_class.migrate
      expect(described_class.connection.tables).to eq([:existing])
    end
  end
end
