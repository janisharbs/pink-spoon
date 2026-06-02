# frozen_string_literal: true

require "ruby_lsp/addon"

require_relative "../../pink_spoon/version"
require_relative "../../pink_spoon/rbi_index"
require_relative "../../pink_spoon/constant_resolver"
require_relative "../../pink_spoon/doc_extractor"
require_relative "hover_listener"
require_relative "definition_listener"
require_relative "completion_listener"
require_relative "code_lens_listener"

module RubyLsp
  module PinkSpoon
    class Addon < ::RubyLsp::Addon
      def activate(global_state, outgoing_queue)
        root = global_state.workspace_path

        @rbi_index         = ::PinkSpoon::RbiIndex.new(root)
        @constant_resolver = ::PinkSpoon::ConstantResolver.new(root, @rbi_index)
        @doc_extractor     = ::PinkSpoon::DocExtractor.new(root)
      end

      def deactivate; end

      def name    = "Pink Spoon"
      def version = ::PinkSpoon::VERSION

      # @override
      def create_hover_listener(response_builder, node_context, dispatcher)
        HoverListener.new(response_builder, node_context, dispatcher, @constant_resolver, @rbi_index, @doc_extractor)
      end

      # @override
      def create_definition_listener(response_builder, uri, node_context, dispatcher)
        DefinitionListener.new(response_builder, uri, node_context, dispatcher, @constant_resolver, @rbi_index, @doc_extractor)
      end

      # @override
      def create_completion_listener(response_builder, node_context, dispatcher, uri)
        CompletionListener.new(response_builder, node_context, dispatcher, uri, @constant_resolver, @rbi_index)
      end

      # @override
      def create_code_lens_listener(response_builder, uri, dispatcher)
        CodeLensListener.new(response_builder, uri, dispatcher)
      end

    end
  end
end
