# frozen_string_literal: true

require "prism"

module PinkSpoon
  # Parses every sorbet/rbi/**/*.rbi file in the project and builds:
  #
  #   @sigs[type][method]   → sig string
  #   @types[type][method]  → return type string
  #   @mixins[type]         → [mixin_type, ...] from extend/include calls
  #
  # Type keys are fully qualified with "::" prefix normalised away.
  # Lookups walk the mixin chain so Hesiod.register_gauge resolves even
  # though the method is defined on Hesiod::Gauge (which Hesiod extends).
  class RbiIndex
    def initialize(root_path)
      @root_path = root_path
      @sigs      = Hash.new { |h, k| h[k] = {} }
      @types     = Hash.new { |h, k| h[k] = {} }
      @defs      = Hash.new { |h, k| h[k] = {} }
      @sources   = Hash.new { |h, k| h[k] = {} }
      @locations = Hash.new { |h, k| h[k] = {} }
      @mixins    = Hash.new { |h, k| h[k] = [] }
      @params    = Hash.new { |h, k| h[k] = {} }
      build
    end

    # Returns the sig string for type#method, or nil.
    # Follows extend/include chain when not found directly.
    def signature_for(type, method_name, _seen = [])
      t = normalise(type)
      return nil if _seen.include?(t)

      direct = @sigs[t][method_name.to_s]
      return direct if direct

      @mixins[t].each do |mixin|
        result = signature_for(mixin, method_name, _seen + [t])
        return result if result
      end

      nil
    end

    # Returns the return-type string for type#method, or nil.
    # Follows extend/include chain when not found directly.
    def return_type_for(type, method_name, _seen = [])
      t = normalise(type)
      return nil if _seen.include?(t)

      direct = @types[t][method_name.to_s]
      return direct if direct

      @mixins[t].each do |mixin|
        result = return_type_for(mixin, method_name, _seen + [t])
        return result if result
      end

      nil
    end

    # Returns markdown hover content for type#method, or nil if we know
    # nothing about the method at all. Prefers the Sorbet sig; falls back
    # to the plain def line so callers always get something useful.
    def hover_content_for(type, method_name, _seen = [])
      t = normalise(type)
      return nil if _seen.include?(t)

      sig      = @sigs[t][method_name.to_s]
      def_line = @defs[t][method_name.to_s]
      source   = @sources[t][method_name.to_s]

      if sig || def_line
        parts = []
        parts << source   if source
        parts << sig      if sig
        parts << def_line if def_line
        body = parts.join("\n")
        return "**`#{t}##{method_name}`** _(via RBI)_\n\n```ruby\n#{body}\n```"
      end

      @mixins[t].each do |mixin|
        result = hover_content_for(mixin, method_name, _seen + [t])
        return result if result
      end

      nil
    end

    # Returns { file:, line: } for the .rbi definition of type#method, or nil.
    # Follows extend/include/superclass chain when not found directly.
    def rbi_location_for(type, method_name, _seen = [])
      t = normalise(type)
      return nil if _seen.include?(t)

      loc = @locations[t][method_name.to_s]
      return loc if loc

      @mixins[t].each do |mixin|
        result = rbi_location_for(mixin, method_name, _seen + [t])
        return result if result
      end

      nil
    end

    # Returns the direct parent/mixin types for the given type (one level, no chain walk).
    def mixins_for(type)
      @mixins[normalise(type)].dup
    end

    # Returns { param_name => type_string } for type#method, or nil.
    # Follows the mixin chain.
    def params_for(type, method_name, _seen = [])
      t = normalise(type)
      return nil if _seen.include?(t)

      direct = @params[t][method_name.to_s]
      return direct if direct && !direct.empty?

      @mixins[t].each do |mixin|
        result = params_for(mixin, method_name, _seen + [t])
        return result if result && !result.empty?
      end

      nil
    end

    # Returns { method_name => sig_or_def_line } for a type including all mixins.
    # Used by the completion listener to enumerate available methods.
    def methods_for(type, _seen = [])
      t = normalise(type)
      return {} if _seen.include?(t)

      result = {}
      @mixins[t].each do |mixin|
        result.merge!(methods_for(mixin, _seen + [t]))
      end

      @defs[t].each do |method, def_line|
        result[method] = @sigs[t][method] || def_line
      end

      result
    end

    # All known types (for debugging / testing).
    def types = @sigs.keys

    private

    def build
      rbi_dir = File.join(@root_path, "sorbet", "rbi")
      return unless File.directory?(rbi_dir)

      Dir.glob("#{rbi_dir}/**/*.rbi").each do |path|
        parse_file(path)
      rescue => e
        $stderr.puts "[pink-spoon] skipping #{path}: #{e.message}"
      end

      $stderr.puts "[pink-spoon] indexed #{@sigs.values.sum(&:size)} signatures " \
                   "across #{@sigs.size} types (#{@mixins.size} with mixins)"
    end

    def parse_file(path)
      source = File.read(path)
      result = Prism.parse(source)

      comment_map = {}
      result.comments.each { |c| comment_map[c.location.start_line] = c.slice }

      visitor = RbiVisitor.new(comment_map)
      visitor.visit(result.value)

      visitor.entries.each do |entry|
        type = normalise(entry[:type])
        @sigs[type][entry[:method]]      = entry[:sig]
        @types[type][entry[:method]]     = entry[:return_type]
        @defs[type][entry[:method]]      = entry[:def_line]
        @params[type][entry[:method]]    = entry[:params] if entry[:params]
        @sources[type][entry[:method]]   = entry[:source] if entry[:source]
        @locations[type][entry[:method]] = { file: path, line: entry[:line] }
      end

      visitor.mixins.each do |type, mixin_list|
        @mixins[normalise(type)].concat(mixin_list.map { normalise(_1) }).uniq!
      end
    end

    def normalise(type)
      type.to_s.delete_prefix("::")
    end

    # ------------------------------------------------------------------
    # Prism AST visitor that walks RBI files and extracts:
    #   - sig+def pairs (entries)
    #   - extend/include calls (mixins)
    # ------------------------------------------------------------------
    class RbiVisitor < Prism::Visitor
      attr_reader :entries, :mixins

      def initialize(comment_map = {})
        @entries     = []
        @mixins      = Hash.new { |h, k| h[k] = [] }
        @scope       = []
        @pending_sig = nil
        @comment_map = comment_map
      end

      def visit_module_node(node)
        push_scope(node.constant_path) { super }
      end

      def visit_class_node(node)
        push_scope(node.constant_path) do
          # Record superclass as a parent so method lookups walk the chain.
          if node.superclass
            type   = @scope.join("::")
            parent = const_path_to_string(node.superclass).delete_prefix("::")
            @mixins[type] << parent unless @mixins[type].include?(parent)
          end
          super
        end
      end

      def visit_call_node(node)
        if node.name == :sig && node.receiver.nil?
          @pending_sig = node.slice
        elsif (node.name == :extend || node.name == :include) && node.receiver.nil?
          record_mixins(node)
        end
        super
      end

      def visit_def_node(node)
        method_name  = node.name.to_s
        sig          = @pending_sig
        @pending_sig = nil

        # Build a plain def line even when no Sorbet sig exists.
        # e.g. "def init_label_set(labels)"
        params    = node.parameters&.slice
        def_line  = params ? "def #{method_name}(#{params})" : "def #{method_name}"

        # Check for a "# source://" comment on the line immediately before this def.
        preceding = @comment_map[node.location.start_line - 1]
        source    = preceding&.match?(/# source:\/\//) ? preceding : nil

        @entries << {
          type:        @scope.join("::"),
          method:      method_name,
          sig:         sig,
          def_line:    def_line,
          return_type: sig ? extract_return_type(sig) : nil,
          params:      sig ? extract_params(sig) : {},
          source:      source,
          line:        node.location.start_line,
        }

        super
      end

      private

      def record_mixins(call_node)
        type = @scope.join("::")
        return if type.empty?

        call_node.arguments&.arguments&.each do |arg|
          name = case arg
                 when Prism::ConstantReadNode      then arg.name.to_s
                 when Prism::ConstantPathNode       then arg.slice.delete_prefix("::")
                 end
          @mixins[type] << name if name
        end
      end

      def push_scope(const_path, &block)
        @scope.push(const_path_to_string(const_path))
        block.call
        @scope.pop
      end

      def const_path_to_string(node)
        return nil if node.nil?
        case node
        when Prism::ConstantReadNode  then node.name.to_s
        when Prism::ConstantPathNode  then [const_path_to_string(node.parent), node.name.to_s].compact.join("::")
        else node.slice
        end
      end

      def extract_return_type(sig)
        match = sig.match(/returns\(\s*([\w:]+)\s*\)/)
        match&.[](1)
      end

      def extract_params(sig)
        m = sig.match(/params\((.+?)\)\s*\./m)
        return {} unless m

        params_str = m[1].gsub(/\s+/, " ").strip
        result     = {}
        depth      = 0
        current    = +""

        params_str.each_char do |c|
          case c
          when "(", "[", "<" then depth += 1; current << c
          when ")", "]", ">" then depth -= 1; current << c
          when ","
            if depth == 0
              store_param(current.strip, result)
              current = +""
            else
              current << c
            end
          else
            current << c
          end
        end
        store_param(current.strip, result) unless current.strip.empty?
        result
      end

      def store_param(pair, result)
        m = pair.match(/^(\w+):\s*(.+)$/)
        return unless m
        result[m[1]] = m[2].strip.delete_prefix("::")
      end
    end
  end
end
