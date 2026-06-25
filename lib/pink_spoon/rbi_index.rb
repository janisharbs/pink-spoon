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
      @root_path       = root_path
      @sigs            = Hash.new { |h, k| h[k] = {} }
      @types           = Hash.new { |h, k| h[k] = {} }
      @defs            = Hash.new { |h, k| h[k] = {} }
      @sources         = Hash.new { |h, k| h[k] = {} }
      @locations       = Hash.new { |h, k| h[k] = {} }
      @mixins          = Hash.new { |h, k| h[k] = [] }
      @params          = Hash.new { |h, k| h[k] = {} }
      @yields              = Hash.new { |h, k| h[k] = {} }
      @const_locations     = {}
      @const_resolve_cache = {}
      @method_type_cache   = {}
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

    # Returns { file:, line: } pointing at the real gem source for a constant,
    # resolved from the "# source://" comment in the RBI file, or nil.
    # Resolution is deferred to call time and nil results are not cached so
    # transient Bundler state changes don't permanently break lookups.
    def const_source_for(type)
      raw = @const_locations[normalise(type)]
      return nil unless raw
      cached = @const_resolve_cache[raw]
      return cached if cached
      loc = resolve_source_uri(raw)
      @const_resolve_cache[raw] = loc if loc
      loc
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

    # Returns the yield type declared in the sig (yields(Type)), or nil.
    # e.g. for `sig { yields(WebMock::RequestSignature).returns(...) }`
    # returns "WebMock::RequestSignature".
    def yield_type_for(type, method_name, _seen = [])
      t = normalise(type)
      return nil if _seen.include?(t)

      direct = @yields[t][method_name.to_s]
      return direct if direct

      @mixins[t].each do |mixin|
        result = yield_type_for(mixin, method_name, _seen + [t])
        return result if result
      end

      nil
    end

    # Returns the first RBI type that defines +method_name+, scanning all
    # indexed types. Used as a last resort when mixin-chain lookups fail
    # (e.g. WebMock methods not wired into RSpec::Core::ExampleGroup).
    def find_type_for_method(method_name)
      name = method_name.to_s
      return @method_type_cache[name] if @method_type_cache.key?(name)

      result = nil
      @sigs.each { |type, methods| result = type and break if methods.key?(name) }
      result ||= begin
        found = nil
        @defs.each { |type, methods| found = type and break if methods.key?(name) }
        found
      end
      @method_type_cache[name] = result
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
        @yields[type][entry[:method]]    = entry[:yield_type] if entry[:yield_type]
        @locations[type][entry[:method]] = { file: path, line: entry[:line] }
      end

      visitor.mixins.each do |type, mixin_list|
        @mixins[normalise(type)].concat(mixin_list.map { normalise(_1) }).uniq!
      end

      visitor.const_sources.each do |type, raw_uri|
        @const_locations[normalise(type)] = raw_uri
      end
    end

    # Parses "# source://gem-name//lib/path/to/file.rb#42" and resolves
    # the gem name to a real file path.
    #
    # Primary: scan $LOAD_PATH for entries containing /gems/<gem-name>-<version>/.
    # $LOAD_PATH is fixed at process start and unaffected by Bundler state changes
    # that ruby-lsp triggers during its indexing phase.
    #
    # Fallback: scan Gem.path directories (covers cases where the gem's lib dir
    # is not explicitly on the load path).
    def resolve_source_uri(comment)
      m = comment.match(%r{source://([^/]+)//(.+?)#(\d+)})
      return nil unless m
      gem_name, rel_path, line = m[1], m[2], m[3].to_i
      lp_pattern = %r{/gems/(#{Regexp.escape(gem_name)}-[^/]+)/}

      $LOAD_PATH.each do |lp|
        next unless (lm = lp.match(lp_pattern))
        gem_dir = lp[0, lp.index(lm[0]) + lm[0].length - 1]
        file = File.join(gem_dir, rel_path)
        return { file: file, line: line } if File.exist?(file)
      end

      Gem.path.each do |gem_base|
        Dir.glob("#{gem_base}/gems/#{gem_name}-*/").sort.reverse.each do |gem_dir|
          file = File.join(gem_dir, rel_path)
          return { file: file, line: line } if File.exist?(file)
        end
      end

      nil
    rescue
      nil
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
      attr_reader :entries, :mixins, :const_sources

      def initialize(comment_map = {})
        @entries       = []
        @mixins        = Hash.new { |h, k| h[k] = [] }
        @const_sources = {}
        @scope         = []
        @pending_sig   = nil
        @comment_map   = comment_map
      end

      def visit_module_node(node)
        source_comment = source_comment_at(node.location.start_line)
        push_scope(node.constant_path) do
          @const_sources[@scope.join("::")] = source_comment if source_comment
          super
        end
      end

      def visit_class_node(node)
        source_comment = source_comment_at(node.location.start_line)
        push_scope(node.constant_path) do
          type = @scope.join("::")
          @const_sources[type] = source_comment if source_comment
          if node.superclass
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

      def visit_constant_write_node(node)
        source_comment = source_comment_at(node.location.start_line)
        if source_comment
          full_name = (@scope + [node.name.to_s]).join("::")
          @const_sources[full_name] = source_comment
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
          yield_type:  sig ? extract_yield_type(sig) : nil,
          params:      sig ? extract_params(sig) : {},
          source:      source,
          line:        node.location.start_line,
        }

        super
      end

      private

      def source_comment_at(start_line)
        c = @comment_map[start_line - 1]
        c if c&.include?("source://")
      end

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

      def extract_yield_type(sig)
        match = sig.match(/yields\(\s*([\w:]+)\s*\)/)
        match&.[](1)&.delete_prefix("::")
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
