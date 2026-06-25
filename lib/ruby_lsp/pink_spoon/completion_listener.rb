# frozen_string_literal: true

module RubyLsp
  module PinkSpoon
    # Fired on every textDocument/completion request.
    #
    # Handles three completion modes:
    #   1. Receiver-qualified call (GAUGE.)  → RBI methods for that type.
    #   2. Bare call / partial identifier    → locals in scope + class methods
    #                                          from RBI + defs in file + RSpec DSL.
    class CompletionListener
      RSPEC_COMPLETIONS = [
        { name: "describe",           snippet: "describe $1 do\n  $0\nend",                      detail: "RSpec · example group" },
        { name: "context",            snippet: "context \"$1\" do\n  $0\nend",                   detail: "RSpec · example group" },
        { name: "it",                 snippet: "it \"$1\" do\n  $0\nend",                        detail: "RSpec · example" },
        { name: "example",            snippet: "example \"$1\" do\n  $0\nend",                   detail: "RSpec · example (alias)" },
        { name: "specify",            snippet: "specify \"$1\" do\n  $0\nend",                   detail: "RSpec · example (alias)" },
        { name: "let",                snippet: "let(:$1) { $0 }",                                detail: "RSpec · memoized helper" },
        { name: "let!",               snippet: "let!(:$1) { $0 }",                               detail: "RSpec · eager helper" },
        { name: "subject",            snippet: "subject { $0 }",                                 detail: "RSpec · subject" },
        { name: "subject!",           snippet: "subject!(:$1) { $0 }",                          detail: "RSpec · named subject" },
        { name: "before",             snippet: "before do\n  $0\nend",                           detail: "RSpec · before hook" },
        { name: "after",              snippet: "after do\n  $0\nend",                            detail: "RSpec · after hook" },
        { name: "around",             snippet: "around do |example|\n  $0\n  example.run\nend", detail: "RSpec · around hook" },
        { name: "shared_examples",    snippet: "shared_examples \"$1\" do\n  $0\nend",           detail: "RSpec · shared examples" },
        { name: "shared_context",     snippet: "shared_context \"$1\" do\n  $0\nend",            detail: "RSpec · shared context" },
        { name: "include_context",    snippet: "include_context \"$1\"",                         detail: "RSpec · include shared context" },
        { name: "include_examples",   snippet: "include_examples \"$1\"",                       detail: "RSpec · include shared examples" },
        { name: "pending",            snippet: "pending \"$1\"",                                 detail: "RSpec · mark pending" },
        { name: "skip",               snippet: "skip \"$1\"",                                   detail: "RSpec · skip example" },
        { name: "aggregate_failures", snippet: "aggregate_failures do\n  $0\nend",              detail: "RSpec · collect failures" },
      ].freeze

      COMPLETION_KIND_METHOD   = 2
      COMPLETION_KIND_VARIABLE = 6
      INSERT_FORMAT_SNIPPET    = 2
      INSERT_FORMAT_PLAINTEXT  = 1

      # Methods universal to all Ruby objects — excluded from core-type completions
      # so we don't flood the list with nil?, frozen?, object_id, etc.
      OBJECT_METHODS = Object.public_instance_methods.freeze

      def initialize(response_builder, node_context, dispatcher, uri, resolver, rbi_index)
        @response_builder = response_builder
        @node_context     = node_context
        @resolver         = resolver
        @rbi_index        = rbi_index
        @uri              = uri

        dispatcher.register(
          self,
          :on_call_node_enter,
          :on_local_variable_read_node_enter,
        )
      end

      def on_call_node_enter(node)
        return unless node.equal?(@node_context.node)

        if node.receiver
          offer_method_completions(node)
        else
          offer_bare_completions(node.name.to_s, node)
        end
      end

      # Partial identifier with no parens (e.g. `con` → `context`, `cre` → `creditor_city`).
      def on_local_variable_read_node_enter(node)
        return unless node.equal?(@node_context.node)
        offer_bare_completions(node.name.to_s, node)
      end

      private

      # ----------------------------------------------------------------
      # Receiver-qualified completions: GAUGE.inc → enumerate RBI methods.
      # ----------------------------------------------------------------
      def offer_method_completions(node)
        nesting      = @node_context.instance_variable_get(:@nesting_nodes)
        program_node = nesting&.find { |n| n.is_a?(Prism::ProgramNode) }
        return unless program_node

        type = @resolver.resolve_receiver_type(node.receiver, program_node, nesting)
        return unless type

        range = loc_to_range(node.message_loc || node.location)

        rbi_methods = @rbi_index.methods_for(type)
        methods = rbi_methods.empty? ? core_ruby_methods_for(type) : rbi_methods

        methods.each do |method_name, sig_or_def|
          @response_builder << Interface::CompletionItem.new(
            label:              method_name,
            filter_text:        method_name,
            kind:               COMPLETION_KIND_METHOD,
            detail:             sig_or_def&.then { |s| s.start_with?("sig") ? s : nil },
            text_edit:          Interface::TextEdit.new(range: range, new_text: method_name),
            insert_text_format: INSERT_FORMAT_PLAINTEXT,
          )
        end
      end

      # ----------------------------------------------------------------
      # Bare completions: locals + class methods + file defs + RSpec DSL.
      # ----------------------------------------------------------------
      def offer_bare_completions(partial, node)
        range = loc_to_range(
          node.is_a?(Prism::CallNode) ? (node.message_loc || node.location) : node.location,
        )

        offer_local_var_completions(partial, range)
        offer_class_method_completions(partial, range)
        offer_file_def_completions(partial, range)
        offer_rspec_completions(partial, range)
      end

      # Local variables in the current scope from NodeContext.
      def offer_local_var_completions(partial, range)
        @node_context.locals_for_scope.each do |sym|
          name = sym.to_s
          next unless partial.empty? || name.start_with?(partial)

          @response_builder << Interface::CompletionItem.new(
            label:              name,
            filter_text:        name,
            kind:               COMPLETION_KIND_VARIABLE,
            detail:             "local variable",
            text_edit:          Interface::TextEdit.new(range: range, new_text: name),
            insert_text_format: INSERT_FORMAT_PLAINTEXT,
          )
        end
      end

      # Methods of the current class from the RBI index (handles typed mixins/parents).
      def offer_class_method_completions(partial, range)
        type = @node_context.fully_qualified_name
        return unless type && !type.empty?

        @rbi_index.methods_for(type).each do |method_name, sig_or_def|
          next unless partial.empty? || method_name.start_with?(partial)

          @response_builder << Interface::CompletionItem.new(
            label:              method_name,
            filter_text:        method_name,
            kind:               COMPLETION_KIND_METHOD,
            detail:             sig_or_def&.then { |s| s.start_with?("sig") ? s : nil },
            text_edit:          Interface::TextEdit.new(range: range, new_text: method_name),
            insert_text_format: INSERT_FORMAT_PLAINTEXT,
          )
        end
      end

      # Scans the current file for `def method_name` lines — catches project-defined
      # methods that aren't in any RBI (e.g. `creditor_city_enabled?`).
      def offer_file_def_completions(partial, range)
        file = @uri.to_s.delete_prefix("file://")
        return unless file && File.exist?(file)

        seen = {}
        File.foreach(file) do |line|
          m = line.match(/\bdef\s+(?:self\.)?(\w[\w!?]*)/)
          next unless m

          name = m[1]
          next if seen[name]
          next unless partial.empty? || name.start_with?(partial)

          seen[name] = true
          @response_builder << Interface::CompletionItem.new(
            label:              name,
            filter_text:        name,
            kind:               COMPLETION_KIND_METHOD,
            detail:             "def",
            text_edit:          Interface::TextEdit.new(range: range, new_text: name),
            insert_text_format: INSERT_FORMAT_PLAINTEXT,
          )
        end
      rescue
        nil
      end

      # RSpec DSL snippets with tab stops.
      def offer_rspec_completions(partial, range)
        RSPEC_COMPLETIONS.each do |item|
          next unless partial.empty? || item[:name].start_with?(partial)

          @response_builder << Interface::CompletionItem.new(
            label:              item[:name],
            filter_text:        item[:name],
            kind:               COMPLETION_KIND_METHOD,
            detail:             item[:detail],
            text_edit:          Interface::TextEdit.new(range: range, new_text: item[:snippet]),
            insert_text_format: INSERT_FORMAT_SNIPPET,
          )
        end
      end

      # Returns method names for core Ruby types (String, Integer, Array, etc.)
      # via reflection when the RBI index has no entries for the type.
      # Excludes Object/Kernel/BasicObject methods to keep the list focused.
      def core_ruby_methods_for(type)
        klass = Object.const_get(type)
        return {} unless klass.is_a?(Module)
        (klass.public_instance_methods - OBJECT_METHODS).sort
          .each_with_object({}) { |m, h| h[m.to_s] = nil }
      rescue NameError, TypeError
        {}
      end

      # Converts a Prism location (1-based lines) to an LSP Range (0-based).
      def loc_to_range(loc)
        Interface::Range.new(
          start: Interface::Position.new(line: loc.start_line - 1, character: loc.start_column),
          end:   Interface::Position.new(line: loc.end_line - 1,   character: loc.end_column),
        )
      end
    end
  end
end
