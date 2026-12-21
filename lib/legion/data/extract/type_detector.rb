# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Data
    module Extract
      module TypeDetector
        include Legion::Logging::Helper

        EXTENSION_MAP = {
          '.pdf'      => :pdf,
          '.docx'     => :docx,
          '.pptx'     => :pptx,
          '.xlsx'     => :xlsx,
          '.xls'      => :xlsx,
          '.md'       => :markdown,
          '.markdown' => :markdown,
          '.txt'      => :text,
          '.csv'      => :csv,
          '.json'     => :json,
          '.jsonl'    => :jsonl,
          '.html'     => :html,
          '.htm'      => :html,
          '.vtt'      => :vtt
        }.freeze

        module_function

        def detect(source:, **)
          return detect_from_path(path: source) if source.is_a?(String) && File.exist?(source)
          return detect_from_io(io: source) if source.respond_to?(:path)

          nil
        end

        def detect_from_path(path:, **)
          ext = File.extname(path).downcase
          EXTENSION_MAP[ext]
        end

        def detect_from_io(io:, **)
          return nil unless io.respond_to?(:path) && io.path

          detect_from_path(path: io.path)
        end
      end
    end
  end
end
