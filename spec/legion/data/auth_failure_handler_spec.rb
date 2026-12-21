# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Data::AuthFailureHandler do
  after { described_class.reset! }

  describe '.auth_failure?' do
    it 'matches role does not exist' do
      error = StandardError.new('FATAL: role "v-legionio-node-abc123" does not exist')
      expect(described_class.auth_failure?(error: error)).to be true
    end

    it 'matches password authentication failed' do
      error = StandardError.new('FATAL: password authentication failed for user "v-legionio-node-abc123"')
      expect(described_class.auth_failure?(error: error)).to be true
    end

    it 'matches no pg_hba.conf entry' do
      error = StandardError.new('FATAL: no pg_hba.conf entry for host "10.0.0.1"')
      expect(described_class.auth_failure?(error: error)).to be true
    end

    it 'does not match unrelated errors' do
      error = StandardError.new('PG::ConnectionBad: could not connect to server: Connection refused')
      expect(described_class.auth_failure?(error: error)).to be false
    end

    it 'matches permission denied for table (revoked credentials)' do
      error = StandardError.new('ERROR: permission denied for table schedules')
      expect(described_class.auth_failure?(error: error)).to be true
    end
  end

  describe '.on_cooldown?' do
    it 'returns false when no reissue has been requested' do
      expect(described_class.on_cooldown?).to be false
    end

    it 'returns true immediately after a reissue request' do
      error = StandardError.new('FATAL: role "dead-role" does not exist')
      described_class.request_reissue(error: error)
      expect(described_class.on_cooldown?).to be true
    end

    it 'reads the live reissue interval and honors an explicit zero' do
      described_class.request_reissue(error: Sequel::DatabaseError.new('permission denied for table example'))
      Legion::Settings.with_overlay(data: { auth_reissue_cooldown: 0 }) do
        expect(described_class.on_cooldown?).to be(false)
      end
      expect(described_class.on_cooldown?).to be(true)
    end
  end

  describe '.handle' do
    it 'does not request a new lease for a query that finishes during shutdown' do
      expect(described_class).not_to receive(:request_reissue)
      Legion::Settings.with_overlay(client: { shutting_down: true }) do
        described_class.handle(error: Sequel::DatabaseError.new('permission denied for table apollo_entries'))
      end
      expect(described_class.on_cooldown?).to be(false)
    end

    it 'preserves the original failure through the installed Sequel hook during shutdown' do
      Sequel.sqlite do |database|
        described_class.install(sequel_db: database)
        Legion::Settings.with_overlay(client: { shutting_down: true }) do
          failure = Sequel::DatabaseError.new('permission denied for table example')
          expect { database.raise_error(failure) }.to raise_error(Sequel::DatabaseError, /permission denied/)
        end
        expect(described_class.on_cooldown?).to be(false)
      end
    end

    it 'calls request_reissue for auth failures' do
      error = StandardError.new('FATAL: role "v-legionio-node-xyz" does not exist')
      expect(described_class).to receive(:request_reissue).with(error: error)
      described_class.handle(error: error)
    end

    it 'does nothing for non-auth errors' do
      error = StandardError.new('connection refused')
      expect(described_class).not_to receive(:request_reissue)
      described_class.handle(error: error)
    end

    it 'does nothing when on cooldown' do
      error = StandardError.new('FATAL: role "v-legionio-node-xyz" does not exist')
      described_class.request_reissue(error: error)
      expect(described_class).not_to receive(:request_reissue)
      described_class.handle(error: error)
    end
  end

  describe '.install' do
    it 'prepends SequelHook on the sequel database singleton class' do
      mock_db = Sequel.sqlite
      described_class.install(sequel_db: mock_db)
      expect(mock_db.singleton_class.ancestors).to include(described_class::SequelHook)
      mock_db.disconnect
    end
  end

  describe '.reset!' do
    it 'clears cooldown state' do
      error = StandardError.new('FATAL: role "dead" does not exist')
      described_class.request_reissue(error: error)
      expect(described_class.on_cooldown?).to be true
      described_class.reset!
      expect(described_class.on_cooldown?).to be false
    end
  end
end
