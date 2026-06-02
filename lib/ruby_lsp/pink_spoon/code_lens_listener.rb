# frozen_string_literal: true

module RubyLsp
  module PinkSpoon
    # Fired on every textDocument/codeLens request.
    # Adds "Run" / "Run in watch mode" code lenses next to RSpec
    # describe/context/it blocks.
    class CodeLensListener
      RSPEC_GROUP_METHODS   = %w[describe context feature scenario].freeze
      RSPEC_EXAMPLE_METHODS = %w[it example specify scenario].freeze

      def initialize(response_builder, uri, dispatcher)
        @response_builder = response_builder
        @uri              = uri

        dispatcher.register(self, :on_call_node_enter)
      end

      def on_call_node_enter(node)
        method_name = node.name.to_s
        return unless RSPEC_GROUP_METHODS.include?(method_name) ||
                      RSPEC_EXAMPLE_METHODS.include?(method_name)
        return if node.receiver  # only bare calls (RSpec DSL)

        description = extract_description(node)
        line        = node.location.start_line - 1  # 0-based

        range = Interface::Range.new(
          start: Interface::Position.new(line: line, character: 0),
          end:   Interface::Position.new(line: line, character: 0),
        )

        @response_builder << Interface::CodeLens.new(
          range:   range,
          command: Interface::Command.new(
            title:     "▶ Run",
            command:   "rubyLsp.runTest",
            arguments: [{ uri: @uri.to_s, name: description, line: line }],
          ),
        )
      end

      private

      def extract_description(node)
        first_arg = node.arguments&.arguments&.first
        case first_arg
        when Prism::StringNode        then first_arg.unescaped
        when Prism::ConstantReadNode  then first_arg.name.to_s
        when Prism::ConstantPathNode  then first_arg.slice
        else
          node.name.to_s
        end
      end
    end
  end
end
