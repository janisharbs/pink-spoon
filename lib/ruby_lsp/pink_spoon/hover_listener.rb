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

        nesting    = @node_context.instance_variable_get(:@nesting_nodes)
        class_node = nesting&.reverse&.find { |n| n.is_a?(Prism::ClassNode) || n.is_a?(Prism::ModuleNode) }
        return unless class_node

        type     = class_node.constant_path.slice.delete_prefix("::")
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

        resolved = @resolver.resolve_from_call(node, program_node)
        return unless resolved

        rbi_content = @rbi_index.hover_content_for(resolved[:type], resolved[:method])
        doc_content = @doc_extractor&.extract(resolved[:type], resolved[:method])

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
        @response_builder.push("**`#{node.name}`** — *#{label}*", category: :documentation)
      rescue
        nil
      end

      private

      def serve_constant_hover(type)
        return unless @doc_extractor

        doc = @doc_extractor.extract_for_constant(type)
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
