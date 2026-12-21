# frozen_string_literal: true

require 'legion/json'
require 'legion/data/extract/handlers/base'

module Legion
  module Data
    module Extract
      module Handlers
        class Jsonl < Legion::Data::Extract::Handlers::Base
          def self.type = :jsonl
          def self.extensions = %w[.jsonl]
          def self.gem_name = nil

          def self.extract(source, **)
            content = source.respond_to?(:read) ? source.read : File.read(source.to_s)
            lines = content.each_line.with_index(1).map do |line, number|
              value = Legion::JSON.load(line.strip)
              value.is_a?(Hash) ? Legion::JSON.dump(value, pretty: true) : value
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :extract_jsonl_line, line: number)
              line.strip
            end
            text = lines.join("\n---\n")
            { text: text, metadata: { lines: lines.size } }
          rescue IOError, SystemCallError, EncodingError => e
            handle_exception(e, level: :warn, handled: true, operation: :extract_jsonl)
            { text: nil, error: e.message }
          end
        end
      end
    end
  end
end
