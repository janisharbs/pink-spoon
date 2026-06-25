# frozen_string_literal: true

module RubyLsp
  module PinkSpoon
    # Fired on every textDocument/definition request.
    # Resolves the call under the cursor, looks up the RBI definition location,
    # and pushes an Interface::Location into the response.
    class DefinitionListener
      def initialize(response_builder, uri, node_context, dispatcher, resolver, rbi_index, doc_extractor = nil)
        @response_builder = response_builder
        @uri              = uri
        @node_context     = node_context
        @resolver         = resolver
        @rbi_index        = rbi_index
        @doc_extractor    = doc_extractor

        dispatcher.register(
          self,
          :on_call_node_enter,
          :on_local_variable_read_node_enter,
          :on_constant_read_node_enter,
          :on_constant_path_node_enter,
          :on_instance_variable_read_node_enter,
          :on_forwarding_super_node_enter,
          :on_super_node_enter,
          :on_symbol_node_enter,
          :on_def_node_enter,
        )
      end

      def on_call_node_enter(node)
        return unless node.equal?(@node_context.node)

        nesting      = @node_context.instance_variable_get(:@nesting_nodes)
        program_node = nesting&.find { |n| n.is_a?(Prism::ProgramNode) }
        return unless program_node

        resolved = @resolver.resolve_from_call(node, program_node, nesting)

        location = if resolved
          source_location(resolved) || rbi_location(resolved)
        end

        # Bare call with no location yet: try RSpec::Core::ExampleGroup.
        # Handles expect, have_been_made, a_request, stub_request, etc.
        if location.nil? && node.receiver.nil? && resolved.nil?
          eg_resolved = { type: "RSpec::Core::ExampleGroup", method: node.name.to_s }
          location = source_location(eg_resolved) || rbi_location(eg_resolved)
        end

        # described_class → go to the class passed to describe(MyClass)
        if location.nil? && node.receiver.nil? && node.name == :described_class
          described = @resolver.described_class_in(program_node)
          if described
            goto_constant(described)
            return
          end
        end

        # Bare call (no explicit receiver): current file first, then nesting.
        # Checking the current file first avoids the project-wide scan in
        # nesting_location picking up a same-named method in a different file
        # (e.g. alphabetically earlier au/.../download.rb vs gb/.../download.rb).
        if location.nil? && node.receiver.nil?
          method_name = node.name.to_s
          location    = current_file_location(method_name) ||
                        nesting_location(method_name, nesting) ||
                        included_module_location(method_name, program_node)
        end

        # Fallback: ruby-lsp resolves LocalVariableReadNode receivers up to the
        # parent CallNode (LocalVariableReadNode is not in the definition node_types
        # list). If method resolution failed, navigate to the receiver variable's
        # declaration instead — that is almost certainly what the user clicked on.
        if location.nil? && node.receiver
          location = receiver_variable_location(node.receiver)
        end

        return unless location

        push_location(location[:file], location[:line])
      end

      def on_constant_read_node_enter(node)
        return unless node.equal?(@node_context.node)

        bare_name = node.name.to_s
        nesting   = @node_context.instance_variable_get(:@nesting_nodes)

        # When the constant is the leading segment of a :: path, look up the full
        # path first. This prevents a same-named ancestor namespace (e.g.
        # Routes::Restrictions) from winning over the intended top-level one.
        if (full_path = leading_constant_path(node))
          lexical_candidates(full_path, nesting).each do |candidate|
            file_loc = @rbi_index.const_source_for(candidate)
            # Reject wrong RBI entries — Tapioca can point to the wrong file.
            if file_loc && @doc_extractor
              file_loc = nil unless @doc_extractor.exact_constant_line(file_loc[:file], candidate)
            end
            file_loc ||= @doc_extractor&.find_constant_source(candidate)
            next unless file_loc

            # Right file found via the full path. Navigate to where bare_name is
            # defined within it (the enclosing module, not the child class).
            line = @doc_extractor&.exact_constant_line(file_loc[:file], bare_name)
            # Navigate even when bare_name has no separate declaration
            # (e.g. `class Restrictions::CreditorRestrictor` with no `module Restrictions`).
            # The RBI verification above already confirmed this is the right file.
            push_location(file_loc[:file], line || 1)
            return
          end
        end

        # Successor-filter fallback: read the immediate child from the parent
        # ConstantPathNode directly. This runs whether or not leading_constant_path
        # succeeded — the parent is always available from @node_context. Candidate
        # "Routes::Restrictions" is rejected when "Routes::Restrictions::CreditorRestrictor"
        # doesn't exist; "Restrictions" is accepted because "Restrictions::CreditorRestrictor" does.
        path_parent = @node_context.parent
        if path_parent.is_a?(Prism::ConstantPathNode)
          suffix = path_parent.child.slice.delete_prefix("::") rescue nil
          if suffix && !suffix.empty?
            lexical_candidates(bare_name, nesting).each do |candidate|
              qualified_child = "#{candidate}::#{suffix}"
              child_loc = @rbi_index.const_source_for(qualified_child)
              if child_loc && @doc_extractor
                child_loc = nil unless @doc_extractor.exact_constant_line(child_loc[:file], qualified_child)
              end
              child_loc ||= @doc_extractor&.find_constant_source(qualified_child)
              next unless child_loc

              location = @rbi_index.const_source_for(candidate)
              if location && @doc_extractor
                location = nil unless @doc_extractor.exact_constant_line(location[:file], candidate)
              end
              location ||= @doc_extractor&.find_constant_source(candidate)
              next unless location

              push_location(location[:file], location[:line])
              return
            end
          end
        end

        goto_constant(bare_name)
      end

      def on_constant_path_node_enter(node)
        return unless node.equal?(@node_context.node)
        goto_constant(node.slice.delete_prefix("::"))
      end

      # Symbol go-to-def: :method_name → def method_name
      def on_symbol_node_enter(node)
        return unless node.equal?(@node_context.node)

        method_name = node.value
        return unless method_name && !method_name.empty?

        loc = current_file_location(method_name)
        return push_location(loc[:file], loc[:line]) if loc

        loc = @doc_extractor&.find_source(
          guess_type_from_nesting(@node_context.instance_variable_get(:@nesting_nodes)),
          method_name
        )
        push_location(loc[:file], loc[:line]) if loc
      rescue
        nil
      end

      # Hover on def: cursor on the method name in a definition
      def on_def_node_enter(node)
        return unless node.equal?(@node_context.node)

        nesting = @node_context.instance_variable_get(:@nesting_nodes)
        type    = qualified_type_from_nesting(nesting)
        return unless type

        loc = source_location({ type: type, method: node.name.to_s })
        push_location(loc[:file], loc[:line]) if loc
      rescue
        nil
      end

      def on_forwarding_super_node_enter(node)
        return unless node.equal?(@node_context.node)
        navigate_super(node)
      end

      def on_super_node_enter(node)
        return unless node.equal?(@node_context.node)
        navigate_super(node)
      end

      def on_instance_variable_read_node_enter(node)
        return unless node.equal?(@node_context.node)

        file = @uri.to_s.delete_prefix("file://")
        return unless file && File.exist?(file)

        ivar_name = node.name.to_s
        read_line = node.location.start_line

        result = Prism.parse_file(file)
        finder = IvarAssignmentFinder.new(ivar_name, read_line)
        finder.visit(result.value)

        if finder.line
          push_location(file, finder.line)
          return
        end

        # Not found in current file — walk the parent class chain.
        nesting      = @node_context.instance_variable_get(:@nesting_nodes)
        current_type = qualified_type_from_nesting(nesting)
        return unless current_type

        @rbi_index.mixins_for(current_type).each do |parent_type|
          loc = @doc_extractor&.find_ivar_in_type(parent_type, ivar_name)
          if loc
            push_location(loc[:file], loc[:line])
            return
          end
        end
      rescue
        nil
      end

      # Handles go-to-definition for real local variables (entry = ..., |entry|, etc).
      def on_local_variable_read_node_enter(node)
        return unless node.equal?(@node_context.node)

        file = @uri.to_s.delete_prefix("file://")
        return unless file && File.exist?(file)

        var_name  = node.name.to_s
        read_line = node.location.start_line

        result = Prism.parse_file(file)
        finder = LocalVariableDefinitionFinder.new(var_name, read_line)
        finder.visit(result.value)
        line = finder.line
        return unless line

        push_location(file, line)
      rescue
        nil
      end

      private

      def navigate_super(node)
        nesting      = @node_context.instance_variable_get(:@nesting_nodes)
        program_node = nesting&.find { |n| n.is_a?(Prism::ProgramNode) }
        return unless program_node

        current_type = qualified_type_from_nesting(nesting)
        return unless current_type

        method_name = EnclosingMethodFinder.new(node.location.start_line).find(program_node)
        return unless method_name

        @rbi_index.mixins_for(current_type).each do |parent_type|
          resolved = { type: parent_type, method: method_name }
          location = rbi_location(resolved) || source_location(resolved)
          if location
            push_location(location[:file], location[:line])
            return
          end
        end
      end

      # When go-to-def is clicked on a local variable or ivar that is the
      # receiver of a method call, navigate to where that variable is declared.
      def receiver_variable_location(receiver)
        file = @uri.to_s.delete_prefix("file://")
        return nil unless file && File.exist?(file)

        result = Prism.parse_file(file)

        case receiver
        when Prism::LocalVariableReadNode
          finder = LocalVariableDefinitionFinder.new(
            receiver.name.to_s,
            receiver.location.start_line,
          )
          finder.visit(result.value)
          { file: file, line: finder.line } if finder.line

        when Prism::InstanceVariableReadNode
          finder = IvarAssignmentFinder.new(
            receiver.name.to_s,
            receiver.location.start_line,
          )
          finder.visit(result.value)
          { file: file, line: finder.line } if finder.line
        end
      rescue
        nil
      end

      # Scans the file AST for include/extend/prepend calls and tries each
      # module as a source for the method. Covers the case where a method comes
      # from an included module that isn't in the RBI mixin chain.
      def included_module_location(method_name, program_node)
        included_module_names(program_node).each do |mod_name|
          resolved = { type: mod_name, method: method_name }
          loc = rbi_location(resolved) || source_location(resolved)
          return loc if loc
        end
        nil
      rescue
        nil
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

      def guess_type_from_nesting(nesting)
        qualified_type_from_nesting(nesting)
      end

      def qualified_type_from_nesting(nesting)
        return nil unless nesting
        parts = nesting
          .select { |n| n.is_a?(Prism::ClassNode) || n.is_a?(Prism::ModuleNode) }
          .map { |n| n.constant_path.slice.delete_prefix("::") }
        parts.empty? ? nil : parts.join("::")
      end

      def goto_constant(bare_name)
        nesting = @node_context.instance_variable_get(:@nesting_nodes)

        lexical_candidates(bare_name, nesting).each do |candidate|
          location = @rbi_index.const_source_for(candidate)

          # Verify the RBI source comment actually defines this constant.
          # Tapioca can write a wrong path (e.g. Routes::Restrictions when the
          # real constant is top-level Restrictions). Reject the RBI result when
          # the target file does not define the expected fully-qualified name.
          if location && @doc_extractor
            location = nil unless @doc_extractor.exact_constant_line(location[:file], candidate)
          end

          location ||= @doc_extractor&.find_constant_source(candidate)
          next unless location

          push_location(location[:file], location[:line])
          return
        end
      end

      def lexical_candidates(bare_name, nesting)
        parts = nesting
          &.select { |n| n.is_a?(Prism::ClassNode) || n.is_a?(Prism::ModuleNode) }
          &.map { |n| n.constant_path.slice.delete_prefix("::") }

        return [bare_name] if parts.nil? || parts.empty?

        candidates = []
        while parts.any?
          candidates << "#{parts.join("::")}::#{bare_name}"
          parts.pop
        end
        candidates << bare_name
        candidates
      end

      def rbi_location(resolved)
        @rbi_index.rbi_location_for(resolved[:type], resolved[:method])
      end

      def source_location(resolved)
        @doc_extractor&.find_source(resolved[:type], resolved[:method])
      end

      # Infer the type from the innermost enclosing class/module in the nesting
      # and look the method up in the RBI index or gem source.
      def nesting_location(method_name, nesting)
        type = qualified_type_from_nesting(nesting)
        return nil unless type

        resolved = { type: type, method: method_name }
        rbi_location(resolved) || source_location(resolved)
      end

      # Last resort: scan the file the user is currently editing.
      # Matches def, let(:name), let!(:name), subject(:name), subject!(:name).
      def current_file_location(method_name)
        file = @uri.to_s.delete_prefix("file://")
        return nil unless file && File.exist?(file)

        e       = Regexp.escape(method_name)
        def_re  = /\bdef\s+(?:self\.)?#{e}(?=[\s\(;]|\z)/
        let_re  = /\blet[!]?\s*\(\s*:#{e}\b/
        subj_re = /\bsubject[!]?\s*\(\s*:#{e}\b/

        File.foreach(file).with_index(1) do |raw, i|
          return { file: file, line: i } if raw.match?(def_re) || raw.match?(let_re) || raw.match?(subj_re)
        end

        nil
      rescue
        nil
      end

      # Returns the full constant path string when +node+ is the leading
      # constant of a ConstantPathNode (e.g. returns "Restrictions::CreditorRestrictor"
      # when +node+ is the `Restrictions` ConstantReadNode in that expression).
      # Returns nil when the constant stands alone (not part of a :: path).
      #
      # ruby-lsp sets NodeContext#parent to the immediate AST parent of the cursor
      # node. For `Restrictions` in `Restrictions::CreditorRestrictor`, that parent
      # is the ConstantPathNode. We confirm our node is the left-hand side by
      # checking that the path's own .parent field (Prism's LHS of ::) is our node.
      def leading_constant_path(node)
        path_node = @node_context.parent
        return nil unless path_node.is_a?(Prism::ConstantPathNode)
        return nil unless path_node.parent.equal?(node)

        path_node.slice.delete_prefix("::")
      rescue
        nil
      end

      def push_location(file, line)
        target_uri = "file://#{file}"

        begin
          existing = @response_builder.response
          return if existing.any? do |item|
            (item.respond_to?(:target_uri) ? item.target_uri : item.uri) == target_uri
          end
        rescue
          # Can't inspect existing results — proceed with the push
        end

        line_lsp = line - 1
        range = Interface::Range.new(
          start: Interface::Position.new(line: line_lsp, character: 0),
          end:   Interface::Position.new(line: line_lsp, character: 0),
        )
        @response_builder << Interface::LocationLink.new(
          target_uri:             target_uri,
          target_range:           range,
          target_selection_range: range,
        )
      end

      # Finds the line where a local variable was last assigned before
      # a given line. Handles plain writes, block params, and method params.
      class LocalVariableDefinitionFinder < Prism::Visitor
        attr_reader :line

        def initialize(var_name, before_line)
          @var_name    = var_name
          @before_line = before_line
          @candidates  = []
        end

        def line
          @candidates.last
        end

        def visit_local_variable_write_node(node)
          record(node)
          super
        end

        def visit_local_variable_operator_write_node(node)
          record(node)
          super
        end

        def visit_local_variable_or_write_node(node)
          record(node)
          super
        end

        def visit_local_variable_and_write_node(node)
          record(node)
          super
        end

        # Method parameters: def foo(entry)
        def visit_required_parameter_node(node)
          record(node)
          super
        end

        def visit_optional_parameter_node(node)
          record(node)
          super
        end

        def visit_rest_parameter_node(node)
          record(node)
          super
        end

        def visit_keyword_rest_parameter_node(node)
          record(node)
          super
        end

        # Block parameters: do |entry|
        def visit_block_parameter_node(node)
          record(node)
          super
        end

        def visit_required_keyword_parameter_node(node)
          record(node)
          super
        end

        def visit_optional_keyword_parameter_node(node)
          record(node)
          super
        end

        private

        def record(node)
          return unless node.name.to_s == @var_name
          line_no = node.location.start_line
          @candidates << line_no if line_no <= @before_line
        end
      end

      # Finds the name of the innermost method def that contains a target line.
      class EnclosingMethodFinder < Prism::Visitor
        def initialize(target_line)
          @target_line = target_line
          @best_name   = nil
          @best_span   = nil
        end

        def find(ast)
          visit(ast)
          @best_name
        end

        def visit_def_node(node)
          loc = node.location
          return super unless @target_line >= loc.start_line && @target_line <= loc.end_line

          span = loc.end_line - loc.start_line
          if @best_span.nil? || span < @best_span
            @best_span = span
            @best_name = node.name.to_s
          end
          super
        end
      end

      # Finds the nearest instance variable write (@ivar = ...) before a given line.
      class IvarAssignmentFinder < Prism::Visitor
        def initialize(ivar_name, before_line)
          @ivar_name   = ivar_name
          @before_line = before_line
          @candidates  = []
        end

        def line
          @candidates.last
        end

        def visit_instance_variable_write_node(node)
          if node.name.to_s == @ivar_name && node.location.start_line <= @before_line
            @candidates << node.location.start_line
          end
          super
        end

        def visit_instance_variable_operator_write_node(node)
          if node.name.to_s == @ivar_name && node.location.start_line <= @before_line
            @candidates << node.location.start_line
          end
          super
        end

        def visit_instance_variable_or_write_node(node)
          if node.name.to_s == @ivar_name && node.location.start_line <= @before_line
            @candidates << node.location.start_line
          end
          super
        end
      end
    end
  end
end
