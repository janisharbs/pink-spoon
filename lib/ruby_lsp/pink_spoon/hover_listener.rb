# frozen_string_literal: true

module RubyLsp
  module PinkSpoon
    # Fired on every textDocument/hover request.
    # Registers for two node types:
    #   on_program_node_enter — captures the root AST so AssignmentFinder can
    #                           scan the whole file for constant assignments.
    #   on_call_node_enter    — resolves the receiver type for the call under
    #                           the cursor and pushes a sig string into the
    #                           hover panel.
    class HoverListener
      def initialize(response_builder, node_context, dispatcher, resolver, rbi_index, doc_extractor = nil)
        @response_builder = response_builder
        @node_context     = node_context
        @resolver         = resolver
        @rbi_index        = rbi_index
        @doc_extractor    = doc_extractor

        dispatcher.register(
          self,
          :on_call_node_enter,
          :on_constant_read_node_enter,
          :on_constant_path_node_enter,
          :on_instance_variable_read_node_enter,
          :on_local_variable_read_node_enter,
        )
      end

      def on_constant_read_node_enter(node)
        return unless node.equal?(@node_context.node)
        serve_constant_hover(node.name.to_s)
      end

      def on_constant_path_node_enter(node)
        return unless node.equal?(@node_context.node)
        serve_constant_hover(node.slice.delete_prefix("::"))
      end

      def on_instance_variable_read_node_enter(node)
        return unless node.equal?(@node_context.node)

        nesting  = @node_context.instance_variable_get(:@nesting_nodes)
        type     = qualified_type_from_nesting(nesting)
        return unless type

        accessor = node.name.to_s.delete_prefix("@")

        content = @rbi_index.hover_content_for(type, accessor)
        return unless content

        @response_builder.push(content, category: :documentation)
      end

      def on_call_node_enter(node)
        return unless node.equal?(@node_context.node)

        nesting      = @node_context.instance_variable_get(:@nesting_nodes)
        program_node = nesting&.find { |n| n.is_a?(Prism::ProgramNode) }
        return unless program_node

        if node.name == :described_class && node.receiver.nil?
          described = @resolver.described_class_in(program_node)
          if described
            @response_builder.push("**`described_class`** → `#{described}`", category: :documentation)
            return
          end
        end

        resolved = @resolver.resolve_from_call(node, program_node)

        if resolved.nil? && node.receiver.nil?
          type     = qualified_type_from_nesting(nesting)
          resolved = { type: type, method: node.name.to_s } if type
        end

        # Bare call with still-unresolved type: try ExampleGroup.
        # Catches RSpec/WebMock methods (expect, have_been_made, a_request, etc.)
        # that arrive via globally-included modules not visible in the file AST.
        if resolved.nil? && node.receiver.nil?
          resolved = { type: "RSpec::Core::ExampleGroup", method: node.name.to_s }
        end

        return unless resolved

        rbi_content = @rbi_index.hover_content_for(resolved[:type], resolved[:method])
        doc_content = @doc_extractor&.extract(resolved[:type], resolved[:method])

        # If the main type chain yielded nothing and this is a bare call, scan the
        # file AST for include/extend declarations and try each module directly.
        # This covers methods that come from included modules not in the RBI chain.
        if rbi_content.nil? && doc_content.nil? && node.receiver.nil?
          rbi_content, doc_content = hover_from_included_modules(resolved[:method], program_node)
        end

        # Global fallback: find any RBI type that defines this method.
        # Handles WebMock/custom methods not wired into the ExampleGroup chain.
        if rbi_content.nil? && doc_content.nil? && node.receiver.nil?
          found_type = @rbi_index.find_type_for_method(resolved[:method])
          if found_type
            rbi_content = @rbi_index.hover_content_for(found_type, resolved[:method])
            doc_content = @doc_extractor&.extract(found_type, resolved[:method])
          end
        end

        content = combine(rbi_content, doc_content)
        return unless content

        @response_builder.push(content, category: :documentation)
      end

      def on_local_variable_read_node_enter(node)
        return unless node.equal?(@node_context.node)

        nesting = @node_context.instance_variable_get(:@nesting_nodes)
        program = nesting&.find { |n| n.is_a?(Prism::ProgramNode) }
        return unless program

        finder = LocalVarKindFinder.new(node.name.to_s, node.location.start_line)
        finder.visit(program)
        return unless finder.kind

        label = case finder.kind
                when :method_param then "parameter"
                when :block_param  then "block parameter"
                else                    "local variable"
                end

        type = @resolver.infer_variable_type(node.name.to_s, program, nesting)
        text = type ? "**`#{node.name}`** — *#{label}* `#{type}`" \
                    : "**`#{node.name}`** — *#{label}*"
        @response_builder.push(text, category: :documentation)
      rescue
        nil
      end

      private

      def hover_from_included_modules(method_name, program_node)
        included_module_names(program_node).each do |mod_name|
          rbi = @rbi_index.hover_content_for(mod_name, method_name)
          doc = @doc_extractor&.extract(mod_name, method_name)
          return [rbi, doc] if rbi || doc
        end
        [nil, nil]
      rescue
        [nil, nil]
      end

      def included_module_names(program_node)
        names = []
        collect_includes(program_node, names)
        names
      end

      def collect_includes(node, names)
        return unless node.is_a?(Prism::Node)
        if node.is_a?(Prism::CallNode) && node.receiver.nil? &&
           %i[include extend prepend].include?(node.name)
          node.arguments&.arguments&.each do |arg|
            name = case arg
                   when Prism::ConstantReadNode then arg.name.to_s
                   when Prism::ConstantPathNode then arg.slice.delete_prefix("::")
                   end
            names << name if name
          end
        end
        node.child_nodes.compact.each { |child| collect_includes(child, names) }
      end

      def qualified_type_from_nesting(nesting)
        return nil unless nesting
        parts = nesting
          .select { |n| n.is_a?(Prism::ClassNode) || n.is_a?(Prism::ModuleNode) }
          .map { |n| n.constant_path.slice.delete_prefix("::") }
        parts.empty? ? nil : parts.join("::")
      end

      def serve_constant_hover(type)
        return unless @doc_extractor

        doc = @doc_extractor.extract_for_constant(type)

        if doc.nil?
          loc = @rbi_index.const_source_for(type)
          doc = @doc_extractor.extract_for_location(loc) if loc
        end

        return unless doc

        @response_builder.push("**`#{type}`**\n\n#{doc}", category: :documentation)
      end

      def combine(rbi, doc)
        return nil unless rbi || doc
        return rbi unless doc
        return doc unless rbi

        "#{rbi}\n\n---\n\n#{doc}"
      end
    end

    # Determines whether a local variable is a method parameter, block
    # parameter, or a plain local variable assignment.
    class LocalVarKindFinder < Prism::Visitor
      def initialize(var_name, before_line)
        @var_name    = var_name
        @before_line = before_line
        @candidates  = []
        @context     = []
      end

      def kind
        @candidates.last&.last
      end

      def visit_def_node(node)
        @context.push(:method)
        super
        @context.pop
      end

      def visit_block_node(node)
        @context.push(:block)
        super
        @context.pop
      end

      def visit_lambda_node(node)
        @context.push(:block)
        super
        @context.pop
      end

      def visit_local_variable_write_node(node)          = record(node, :local_var) || super
      def visit_local_variable_operator_write_node(node) = record(node, :local_var) || super
      def visit_local_variable_or_write_node(node)       = record(node, :local_var) || super
      def visit_local_variable_and_write_node(node)      = record(node, :local_var) || super

      def visit_required_parameter_node(node)         = record_param(node) || super
      def visit_optional_parameter_node(node)         = record_param(node) || super
      def visit_rest_parameter_node(node)             = record_param(node) || super
      def visit_keyword_rest_parameter_node(node)     = record_param(node) || super
      def visit_block_parameter_node(node)            = record_param(node) || super
      def visit_required_keyword_parameter_node(node) = record_param(node) || super
      def visit_optional_keyword_parameter_node(node) = record_param(node) || super

      private

      def record_param(node)
        kind = @context.last == :block ? :block_param : :method_param
        record(node, kind)
      end

      def record(node, kind)
        return unless node.name.to_s == @var_name
        line_no = node.location.start_line
        @candidates << [line_no, kind] if line_no <= @before_line
      end
    end
  end
end
