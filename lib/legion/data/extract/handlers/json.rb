# frozen_string_literal: true

require 'legion/json'
require 'legion/data/extract/handlers/base'

module Legion
  module Data
    module Extract
      module Handlers
        class Json < Legion::Data::Extract::Handlers::Base
          def self.type = :json
          def self.extensions = %w[.json]
          def self.gem_name = nil

          def self.extract(source, **)
            content = source.respond_to?(:read) ? source.read : File.read(source.to_s)
            parsed = Legion::JSON.load(content)
            text = parsed.nil? ? content.strip : Legion::JSON.dump(parsed, pretty: true)
            { text: text, metadata: { keys: parsed.is_a?(Hash) ? parsed.keys.map(&:to_s) : nil } }
          rescue Legion::JSON::ParseError, IOError, SystemCallError, EncodingError => e
            handle_exception(e, level: :warn, handled: true, operation: :extract_json)
            { text: nil, error: e.message }
          end
        end
      end
    end
  end
end
