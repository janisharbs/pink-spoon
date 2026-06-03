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
    # Prepended to RubyLsp::Requests::Definition to handle local variable
    # go-to-definition. Ruby-lsp excludes LocalVariableReadNode from its
    # node_types list, so when the cursor is on a local variable (including
    # when it is the receiver of a method call), ruby-lsp sets target = nil
    # and calls no listeners. This patch does a second locate pass for that
    # exact case and dispatches to pink-spoon's DefinitionListener.
    module LocalVariableDefinitionFallback
      class << self
        attr_accessor :addon_instance
      end

      def initialize(document, global_state, position, dispatcher, sorbet_level)
        super

        return if @target
        return unless document.is_a?(RubyLsp::RubyDocument)

        char_position, _ = document.find_index_by_position(position)
        lv_context = RubyLsp::RubyDocument.locate(
          document.ast,
          char_position,
          node_types: [Prism::LocalVariableReadNode],
          code_units_cache: document.code_units_cache,
        )
        return unless lv_context.node.is_a?(Prism::LocalVariableReadNode)

        addon = LocalVariableDefinitionFallback.addon_instance
        return unless addon

        @_lv_dispatcher = Prism::Dispatcher.new
        addon.create_definition_listener(@response_builder, document.uri, lv_context, @_lv_dispatcher)
        @_lv_target = lv_context.node
      end

      def perform
        result = super
        if @_lv_target && @_lv_dispatcher && result.empty?
          @_lv_dispatcher.dispatch_once(@_lv_target)
          return @response_builder.response
        end
        result
      end
    end

    # Same pattern as LocalVariableDefinitionFallback but for hover.
    # Hover#perform returns nil when target is nil; here we intercept,
    # do a second locate for LocalVariableReadNode, and return hover content.
    module LocalVariableHoverFallback
      class << self
        attr_accessor :addon_instance
      end

      def initialize(document, global_state, position, dispatcher, sorbet_level)
        super

        return if @target
        return unless document.is_a?(RubyLsp::RubyDocument)

        char_position, _ = document.find_index_by_position(position)
        lv_context = RubyLsp::RubyDocument.locate(
          document.ast,
          char_position,
          node_types: [Prism::LocalVariableReadNode],
          code_units_cache: document.code_units_cache,
        )
        return unless lv_context.node.is_a?(Prism::LocalVariableReadNode)

        addon = LocalVariableHoverFallback.addon_instance
        return unless addon

        @_lv_hover_builder = RubyLsp::ResponseBuilders::Hover.new
        @_lv_hover_dispatcher = Prism::Dispatcher.new
        addon.create_hover_listener(@_lv_hover_builder, lv_context, @_lv_hover_dispatcher)
        @_lv_hover_target = lv_context.node
      end

      def perform
        result = super
        return result if result

        return nil unless @_lv_hover_target && @_lv_hover_dispatcher

        @_lv_hover_dispatcher.dispatch_once(@_lv_hover_target)
        return nil if @_lv_hover_builder.empty?

        RubyLsp::Interface::Hover.new(
          contents: RubyLsp::Interface::MarkupContent.new(
            kind: "markdown",
            value: @_lv_hover_builder.response,
          ),
        )
      end
    end

    class Addon < ::RubyLsp::Addon
      def activate(global_state, outgoing_queue)
        root = global_state.workspace_path

        @rbi_index         = ::PinkSpoon::RbiIndex.new(root)
        @constant_resolver = ::PinkSpoon::ConstantResolver.new(root, @rbi_index)
        @doc_extractor     = ::PinkSpoon::DocExtractor.new(root)

        unless RubyLsp::Requests::Definition.ancestors.include?(LocalVariableDefinitionFallback)
          LocalVariableDefinitionFallback.addon_instance = self
          RubyLsp::Requests::Definition.prepend(LocalVariableDefinitionFallback)
        end

        unless RubyLsp::Requests::Hover.ancestors.include?(LocalVariableHoverFallback)
          LocalVariableHoverFallback.addon_instance = self
          RubyLsp::Requests::Hover.prepend(LocalVariableHoverFallback)
        end
      end

      def deactivate
        LocalVariableDefinitionFallback.addon_instance = nil
        LocalVariableHoverFallback.addon_instance = nil
      end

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
