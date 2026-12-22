# frozen_string_literal: true

require 'spec_helper'
require 'legion/data/extract'
require 'legion/data/extract/handlers/text'
require 'legion/data/extract/handlers/markdown'
require 'legion/data/extract/handlers/csv'
require 'legion/data/extract/handlers/json'
require 'legion/data/extract/handlers/jsonl'
require 'tempfile'
require 'open3'
require 'rbconfig'

RSpec.describe Legion::Data::Extract do
  describe '.extract' do
    context 'with unknown type' do
      it 'returns error' do
        result = described_class.extract('test string', type: :auto)
        expect(result[:success]).to be false
        expect(result[:error]).to eq(:unknown_type)
        expect(result[:extract_id]).to match(/\A[0-9a-f-]{36}\z/)
        expect(result[:step_timings].map { |step| step[:name] }).to include('detect_type')
      end
    end

    context 'with explicit unknown type' do
      it 'returns no_handler error' do
        result = described_class.extract('test', type: :foobar)
        expect(result[:success]).to be false
        expect(result[:error]).to eq(:no_handler)
      end
    end
  end

  describe '.supported_types' do
    it 'returns an array of symbols' do
      types = described_class.supported_types
      expect(types).to be_an(Array)
      types.each { |t| expect(t).to be_a(Symbol) }
    end
  end

  describe '.can_extract?' do
    it 'returns false for unregistered types' do
      expect(described_class.can_extract?(:foobar)).to be false
    end
  end

  describe '.register_handler' do
    it 'keeps explicit aliases alongside the declared handler type' do
      handler = Legion::Data::Extract::Handlers::Text
      registry = Legion::Data::Extract::Handlers::Base.register(handler)
      expect(registry).to include(text: handler, markdown: Legion::Data::Extract::Handlers::Markdown)
      expect(registry).to be_frozen
      updated = described_class.register_handler(:custom_text, handler)
      expect(updated).to include(custom_text: handler, text: handler)
      expect(updated).to be_frozen
      expect(described_class.can_extract?('custom_text')).to be(true)
      expect(described_class.extract(StringIO.new('alias'), type: :custom_text)).to include(success: true, text: 'alias')
    end

    it 'discovers nested handlers and preserves an override registered before the first extraction' do
      script = <<~RUBY
        require 'legion/data/extract'
        class DocumentHandler < Legion::Data::Extract::Handlers::Base
        end
        class ParagraphHandler < DocumentHandler
          def self.type = :paragraph
          def self.extract(source) = { text: source.upcase }
        end
        Legion::Data::Extract.register_handler(:text, ParagraphHandler)
        result = Legion::Data::Extract.extract('custom', type: :text)
        abort 'override lost' unless result[:success] && result[:text] == 'CUSTOM'
        abort 'indirect handler missing' unless Legion::Data::Extract::Handlers::Base.for_type(:paragraph) == ParagraphHandler
      RUBY
      _output, errors, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script)
      expect(status.success?).to be(true), errors
    end
  end

  describe '.extract with builtin handlers' do
    it 'loads a handler on the first extraction, before any registry query' do
      script = <<~RUBY
        require 'legion/data'
        require 'stringio'
        result = Legion::Data::Extract.extract(StringIO.new('first extraction'), type: :text)
        abort 'first extraction failed' unless result[:success] && result[:text] == 'first extraction'
      RUBY
      _output, errors, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script)
      expect(status.success?).to be(true), errors
    end

    it 'reports a handler failure and returns its error and persisted step timings' do
      failure = RuntimeError.new('unsupported document layout')
      allow(Legion::Data::Extract::Handlers::Text).to receive(:extract).and_raise(failure)
      allow(described_class).to receive(:handle_exception).and_call_original

      result = described_class.extract('document', type: :text)

      expect(result).to include(success: false, text: nil, error: failure.message, type: :text)
      expect(described_class).to have_received(:handle_exception).with(failure, level: :error, handled: true, operation: :extract, type: :text)
      expect(result[:step_timings].last).to include(name: 'handler_extract', status: 'error', error: "RuntimeError: #{failure.message}")
      rows = Legion::Data::Model::ExtractStepTiming.where(extract_id: result.fetch(:extract_id))
      expect(rows.count).to eq(4)
      expect(rows.where(name: 'handler_extract').get(:status)).to eq('error')
    end

    it 'retains the original error and timing when the detector cannot read a file' do
      stub_const('Legion::Process', Module.new)
      allow(Legion::Data::Extract::TypeDetector).to receive(:detect).and_raise(IOError, 'unreadable file')
      result = described_class.extract('document.pdf')
      expect(result).to include(success: false, error: 'unreadable file')
      expect(result[:step_timings]).to contain_exactly(hash_including(name: 'detect_type', status: 'error', duration_ms: be >= 0))
    end

    it 'uses the Ruby monotonic clock with the daemon process class loaded' do
      stub_const('Legion::Process', Module.new)
      Tempfile.create(['clock', '.txt']) do |file|
        file.write('Extract this text')
        file.flush
        result = described_class.extract(file.path)
        expect(result).to include(success: true, text: 'Extract this text')
        expect(result[:step_timings]).to include(hash_including(name: 'handler_extract', status: 'success', duration_ms: be >= 0))
        rows = Legion::Data::Model::ExtractStepTiming.where(extract_id: result[:extract_id]).all
        expect(rows.map(&:name)).to contain_exactly('detect_type', 'resolve_handler', 'check_availability', 'handler_extract')
        expect(rows.map(&:status).uniq).to eq(['success'])
      end
    end

    it 'extracts a text file by path' do
      f = Tempfile.new(['test', '.txt'])
      f.write('integration test')
      f.flush
      result = described_class.extract(f.path)
      expect(result[:success]).to be true
      expect(result[:text]).to eq('integration test')
      expect(result[:type]).to eq(:text)
      expect(result[:step_timings].map { |step| step[:name] }).to include(
        'detect_type', 'resolve_handler', 'check_availability', 'handler_extract'
      )
    ensure
      f&.close!
    end

    it 'extracts with explicit type override' do
      f = Tempfile.new(['test', '.unknown'])
      f.write('forced text')
      f.flush
      result = described_class.extract(f.path, type: :text)
      expect(result[:success]).to be true
      expect(result[:text]).to eq('forced text')
    ensure
      f&.close!
    end
  end
end
