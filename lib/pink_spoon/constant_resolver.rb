# frozen_string_literal: true

require "prism"

module PinkSpoon
  # Given a file + cursor position, figures out:
  #   1. What constant the receiver resolves to (e.g. EnabledFeatureGauge → Prometheus::Client::Gauge)
  #   2. What method name is under the cursor
  #
  # Returns { type: "Prometheus::Client::Gauge", method: "init_label_set" } or nil.
  #
  # Resolution strategy (in order):
  #   a. Walk up the AST to find the call node under the cursor.
  #   b. If the receiver is a constant, look it up as an assignment in the same file.
  #   c. If the receiver is a local variable, resolve its type from assignments or block params.
  #   d. Follow the RHS chain through the RBI index (register_gauge → Gauge, .freeze → passthrough).
  #   e. For Foo.new(...), the type is Foo directly (Sorbet rarely types .new explicitly).
  class ConstantResolver
    PASSTHROUGH_METHODS = %w[freeze dup clone tap then yield_self].freeze

    # These always return String regardless of receiver type.
    UNIVERSAL_STRING_METHODS = %w[to_s to_str inspect].freeze

    # String methods that return String when called on a String receiver.
    # Used as a fallback when no RBI data is available for the core library.
    STRING_SELF_RETURNING_METHODS = %w[
      tr tr_s encode force_encoding b
      gsub sub gsub! sub!
      strip lstrip rstrip strip! lstrip! rstrip!
      chomp chop chomp! chop!
      upcase downcase swapcase capitalize
      upcase! downcase! swapcase! capitalize!
      reverse reverse! squeeze delete scrub
      unicode_normalize unicode_normalize!
      replace insert prepend center ljust rjust
      slice [] + * %
    ].freeze

    RSPEC_EXAMPLE_GROUP_METHODS = %w[
      it example specify
      context describe
      let let!
      subject subject!
      before after around
      pending skip
      include_context include_examples include_shared_examples_for
      shared_examples shared_context shared_examples_for
      aggregate_failures
      described_class
    ].freeze

    RSPEC_MODULE_METHODS = %w[describe shared_examples shared_context shared_examples_for].freeze

    # Methods that yield each element of their receiver collection.
    ENUMERATION_METHODS = %w[
      each map select reject flat_map filter_map find detect
      each_with_index each_with_object collect sum min_by max_by
      sort_by group_by
    ].freeze

    def initialize(root_path, rbi_index)
      @root_path = root_path
      @rbi_index = rbi_index
    end

    # Entry point for the ruby-lsp addon.
    # Returns { type:, method: } or nil.
    def resolve_from_call(call_node, program_node, nesting = nil)
      return nil unless call_node

      method_name = call_node.name.to_s
      receiver    = call_node.receiver

      unless receiver
        type = infer_rspec_receiver(method_name)
        return type ? { type: type, method: method_name } : nil
      end

      @_call_line = call_node.location.start_line
      @_nesting   = nesting

      type = resolve_receiver(receiver, program_node, nil)
      return nil unless type

      { type: type, method: method_name }
    ensure
      @_call_line = nil
      @_nesting   = nil
    end

    # Returns the inferred type of a local variable (including block params), or nil.
    # Used by hover to show type info alongside the "block parameter" label.
    def infer_variable_type(var_name, program_node, nesting = nil)
      @_nesting = nesting
      find_local_var_type(var_name, program_node, nil)
    rescue
      nil
    ensure
      @_nesting = nil
    end

    # Returns the class name passed to the outermost describe(MyClass) block, or nil.
    def described_class_in(program_node)
      find_described_class(program_node)
    end

    # Public entry point for completion: returns the type string of a receiver node.
    def resolve_receiver_type(receiver_node, program_node, nesting = nil)
      @_nesting = nesting
      resolve_receiver(receiver_node, program_node, nil)
    ensure
      @_nesting = nil
    end

    # Standalone server entry point. Returns { type:, method: } or nil.
    def resolve_at(file, line, col)
      return nil unless file && File.exist?(file)

      source = File.read(file)
      result = Prism.parse(source)

      call = innermost_call_at(result.value, line, col)
      return nil unless call

      method_name = call.name.to_s
      receiver    = call.receiver

      unless receiver
        type = infer_rspec_receiver(method_name)
        return type ? { type: type, method: method_name } : nil
      end

      type = resolve_receiver(receiver, result.value, source)
      return nil unless type

      { type: type, method: method_name }
    end

    private

    # ------------------------------------------------------------------
    # AST walking helpers
    # ------------------------------------------------------------------

    def innermost_call_at(root, lsp_line, lsp_col)
      target_line = lsp_line + 1

      best = nil
      walk(root) do |node|
        next unless node.is_a?(Prism::CallNode)
        loc = node.location
        next unless covers?(loc, target_line, lsp_col)
        best = node if best.nil? || span(node) < span(best)
      end
      best
    end

    def covers?(loc, line, col)
      return false if line < loc.start_line || line > loc.end_line
      return false if line == loc.start_line && col < loc.start_column
      return false if line == loc.end_line   && col > loc.end_column
      true
    end

    def span(node)
      loc = node.location
      (loc.end_line - loc.start_line) * 100_000 + (loc.end_column - loc.start_column)
    end

    def walk(node, &block)
      return unless node.is_a?(Prism::Node)
      block.call(node)
      node.child_nodes.compact.each { |child| walk(child, &block) }
    end

    # ------------------------------------------------------------------
    # Receiver resolution
    # _seen guards against infinite recursion when local variables
    # reference themselves (e.g. `entries = entries.first`).
    # ------------------------------------------------------------------

    def resolve_receiver(receiver, ast, source, _seen = [])
      case receiver
      when Prism::ConstantReadNode
        const_name = receiver.name.to_s
        resolve_constant(const_name, ast, source, _seen) || const_name
      when Prism::ConstantPathNode
        receiver.slice.delete_prefix("::")
      when Prism::LocalVariableReadNode
        name = receiver.name.to_s
        guard = "lv:#{name}"
        return nil if _seen.include?(guard)
        find_local_var_type(name, ast, source, _seen + [guard])
      when Prism::InstanceVariableReadNode
        ivar  = receiver.name.to_s
        guard = "iv:#{ivar}"
        return nil if _seen.include?(guard)
        find_ivar_type(ivar, ast, source, _seen + [guard])
      when Prism::CallNode
        # described_class → the class passed to the outermost describe(MyClass)
        if receiver.name == :described_class && receiver.receiver.nil?
          return find_described_class(ast)
        end
        # Bare call used as a receiver (e.g. have_been_made.once).
        # Try ExampleGroup mixin chain, then a global RBI search so that
        # WebMock/custom methods work even without an explicit mixin link.
        if receiver.receiver.nil?
          rspec_return = follow_chain("RSpec::Core::ExampleGroup", receiver.name.to_s)
          return rspec_return if rspec_return
          found_type = @rbi_index.find_type_for_method(receiver.name.to_s)
          if found_type
            ret = @rbi_index.return_type_for(found_type, receiver.name.to_s)
            return ret if ret
          end
        end
        # T.must(x) → resolve x
        if receiver.name == :must && t_module?(receiver.receiver)
          arg = receiver.arguments&.arguments&.first
          return arg ? resolve_receiver(arg, ast, source, _seen) : nil
        end
        # T.cast(x, Type) / T.let(x, Type) → return Type
        if (receiver.name == :cast || receiver.name == :let) && t_module?(receiver.receiver)
          type_arg = receiver.arguments&.arguments&.[](1)
          return type_arg ? type_from_node(type_arg) : nil
        end
        # Constructor: Foo.new(...) → instance type is Foo.
        if receiver.name == :new && receiver.receiver
          case receiver.receiver
          when Prism::ConstantReadNode  then return receiver.receiver.name.to_s
          when Prism::ConstantPathNode  then return receiver.receiver.slice.delete_prefix("::")
          end
        end
        inner_type  = resolve_receiver(receiver.receiver, ast, source, _seen)
        method_name = receiver.name.to_s
        follow_chain(inner_type, method_name)
      else
        nil
      end
    end

    def resolve_constant(const_name, ast, source, _seen = [])
      AssignmentFinder.new(const_name).find(ast)&.then do |rhs|
        resolve_rhs(rhs, ast, source, _seen)
      end
    end

    def resolve_rhs(rhs, ast, source, _seen = [])
      case rhs
      when Prism::ConstantReadNode
        rhs.name.to_s
      when Prism::ConstantPathNode
        rhs.slice.delete_prefix("::")
      when Prism::CallNode
        # Constructor shortcut — same reasoning as resolve_receiver.
        if rhs.name == :new && rhs.receiver
          case rhs.receiver
          when Prism::ConstantReadNode  then return rhs.receiver.name.to_s
          when Prism::ConstantPathNode  then return rhs.receiver.slice.delete_prefix("::")
          end
        end
        inner_type  = resolve_receiver(rhs.receiver, ast, source, _seen)
        method_name = rhs.name.to_s
        follow_chain(inner_type, method_name)
      else
        nil
      end
    end

    def follow_chain(type, method_name)
      return type if PASSTHROUGH_METHODS.include?(method_name)
      return "String" if UNIVERSAL_STRING_METHODS.include?(method_name)
      return nil unless type

      clean = unwrap_sorbet_wrapper(type)
      # Strip generic parameters before RBI lookup: T::Array[Account] → T::Array
      base  = clean.sub(/\[.*\]\z/, "")
      ret   = @rbi_index.return_type_for(base, method_name)&.delete_prefix("::")
      return unwrap_sorbet_wrapper(ret) if ret

      # Fall back to known String method return types when RBI data is absent.
      return base if base == "String" && STRING_SELF_RETURNING_METHODS.include?(method_name)

      nil
    end

    def unwrap_sorbet_wrapper(type)
      return nil unless type
      if (m = type.match(/\AT\.nilable\((.+)\)\z/))
        return m[1].strip.delete_prefix("::")
      end
      if (m = type.match(/\AT\.any\((.+)\)\z/))
        non_nil = m[1].split(",").map(&:strip).reject { |t| t =~ /\ANilClass\z/i }
        return non_nil.first&.delete_prefix("::") unless non_nil.empty?
      end
      type
    end

    def t_module?(node)
      node.is_a?(Prism::ConstantReadNode) && node.name == :T
    end

    def type_from_node(node)
      case node
      when Prism::ConstantReadNode then node.name.to_s
      when Prism::ConstantPathNode then node.slice.delete_prefix("::")
      end
    end

    def infer_rspec_receiver(method_name)
      return "RSpec::Core::ExampleGroup" if RSPEC_EXAMPLE_GROUP_METHODS.include?(method_name)
      return "RSpec" if RSPEC_MODULE_METHODS.include?(method_name)
      nil
    end

    def find_described_class(ast)
      finder = DescribedClassFinder.new
      finder.visit(ast)
      finder.result
    end

    # ------------------------------------------------------------------
    # Local variable type resolution
    # ------------------------------------------------------------------

    # Resolves the type of a local variable by:
    #   1. Finding its most recent assignment and resolving the RHS.
    #   2. Falling back to block parameter inference (entries.each { |e| }).
    def find_local_var_type(var_name, ast, source, _seen = [])
      # Direct assignments: var = <rhs>
      LocalAssignmentFinder.new(var_name).find_all(ast).each do |rhs|
        type = resolve_rhs(rhs, ast, source, _seen)
        return type if type
      end

      # Strategy 2b: method parameter type from RBI sig
      param_type = find_method_param_type(var_name)
      return param_type if param_type

      # Block parameter: method { |var| } — infer type from the enclosing call.
      finder = BlockParamFinder.new(var_name)
      finder.visit(ast)
      return nil unless finder.enclosing_call

      call        = finder.enclosing_call
      method_name = call.name.to_s

      receiver_type = if call.receiver
        resolve_receiver(call.receiver, ast, source, _seen)
      else
        # Bare call (e.g. stub_request { |req| }): try ExampleGroup then global.
        @rbi_index.return_type_for("RSpec::Core::ExampleGroup", method_name) ||
          begin
            ft = @rbi_index.find_type_for_method(method_name)
            ft ? "#{ft}" : nil
          end
      end
      return nil unless receiver_type

      # Prefer the explicit yield type declared in the sig (yields(SomeType)).
      yt = @rbi_index.yield_type_for(receiver_type, method_name)
      # For bare calls that resolved via find_type_for_method, also try that type.
      if yt.nil? && call.receiver.nil?
        ft = @rbi_index.find_type_for_method(method_name)
        yt = @rbi_index.yield_type_for(ft, method_name) if ft
      end
      return yt if yt

      if ENUMERATION_METHODS.include?(method_name)
        extract_element_type(receiver_type)
      else
        ret = @rbi_index.return_type_for(receiver_type, method_name)
        ret ? extract_element_type(ret) : nil
      end
    end

    # Extracts X from generic types like T::Array[X], T::Enumerator[X].
    # Resolves the type of an instance variable by scanning its assignments.
    def find_ivar_type(ivar_name, ast, source, _seen = [])
      IvarTypeFinder.new(ivar_name).find_all(ast).each do |rhs|
        type = resolve_rhs(rhs, ast, source, _seen)
        return type if type
      end
      nil
    end

    # Looks up the Sorbet-declared type of a method parameter from the RBI index.
    # Requires @_call_line and @_nesting to be set (done in resolve_from_call).
    def find_method_param_type(param_name)
      return nil unless @_call_line && @_nesting

      current_type = qualified_type_from_nesting(@_nesting)
      method_name  = EnclosingDefFinder.new(@_call_line).find(
        @_nesting.find { |n| n.is_a?(Prism::ProgramNode) }
      )
      return nil unless method_name

      params = @rbi_index.params_for(current_type, method_name)
      raw    = params&.[](param_name)
      raw ? unwrap_sorbet_wrapper(raw) : nil
    end

    def qualified_type_from_nesting(nesting)
      return nil unless nesting
      parts = nesting
        .select { |n| n.is_a?(Prism::ClassNode) || n.is_a?(Prism::ModuleNode) }
        .map { |n| n.constant_path.slice.delete_prefix("::") }
      parts.empty? ? nil : parts.join("::")
    end

    def extract_element_type(type_str)
      return nil unless type_str
      m = type_str.match(/\[(\w+(?:::\w+)*)\]$/)
      m&.[](1)
    end

    # ------------------------------------------------------------------
    # Inner classes
    # ------------------------------------------------------------------

    # Collects all RHS nodes for `@ivar = rhs` and `@ivar ||= rhs` writes.
    class IvarTypeFinder < Prism::Visitor
      def initialize(ivar_name)
        @ivar_name = ivar_name
        @results   = []
      end

      def find_all(ast)
        visit(ast)
        @results
      end

      def visit_instance_variable_write_node(node)
        @results << node.value if node.name.to_s == @ivar_name
        super
      end

      def visit_instance_variable_or_write_node(node)
        @results << node.value if node.name.to_s == @ivar_name
        super
      end
    end

    # Finds the name of the innermost def containing a target line.
    class EnclosingDefFinder < Prism::Visitor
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

    class AssignmentFinder < Prism::Visitor
      def initialize(const_name)
        @const_name = const_name
        @result     = nil
      end

      def find(ast)
        visit(ast)
        @result
      end

      def visit_constant_write_node(node)
        @result = node.value if node.name.to_s == @const_name
        super
      end

      def visit_constant_path_write_node(node)
        @result = node.value if node.target.slice == @const_name
        super
      end
    end

    # Collects all RHS nodes for `var_name = <rhs>` local variable writes.
    class LocalAssignmentFinder < Prism::Visitor
      def initialize(var_name)
        @var_name = var_name
        @results  = []
      end

      def find_all(ast)
        visit(ast)
        @results
      end

      def visit_local_variable_write_node(node)
        @results << node.value if node.name.to_s == @var_name
        super
      end

      def visit_local_variable_operator_write_node(node)
        @results << node.value if node.name.to_s == @var_name
        super
      end

      def visit_local_variable_or_write_node(node)
        @results << node.value if node.name.to_s == @var_name
        super
      end
    end

    # Finds the class constant passed as the first argument to the outermost
    # describe(MyClass) or RSpec.describe(MyClass) call in the file.
    class DescribedClassFinder < Prism::Visitor
      attr_reader :result

      def visit_call_node(node)
        if node.name == :describe && @result.nil?
          first = node.arguments&.arguments&.first
          @result = case first
                    when Prism::ConstantReadNode then first.name.to_s
                    when Prism::ConstantPathNode then first.slice.delete_prefix("::")
                    end
        end
        super
      end
    end

    # Finds the CallNode whose block introduces `var_name` as a parameter.
    # e.g.  entries.each { |entry| }  →  enclosing_call = entries.each(...)
    class BlockParamFinder < Prism::Visitor
      attr_reader :enclosing_call

      def initialize(var_name)
        @var_name       = var_name
        @enclosing_call = nil
        @call_stack     = []
      end

      def visit_call_node(node)
        @call_stack.push(node)
        super
        @call_stack.pop
      end

      def visit_block_node(node)
        return super if @enclosing_call

        # BlockParametersNode wraps a ParametersNode which holds .requireds
        block_params = node.parameters
        return super unless block_params

        inner = block_params.is_a?(Prism::BlockParametersNode) ? block_params.parameters : block_params
        return super unless inner

        found = inner.requireds&.any? do |p|
          p.is_a?(Prism::RequiredParameterNode) && p.name.to_s == @var_name
        end

        if found
          @enclosing_call = @call_stack.last
        else
          super
        end
      end
    end
  end
end
