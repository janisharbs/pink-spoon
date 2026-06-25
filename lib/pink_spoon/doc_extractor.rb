# frozen_string_literal: true

require "open3"

module PinkSpoon
  # Fetches YARD/RDoc comments from installed gem source files for a given
  # type + method. Handles both regular `def` and DSL-style definitions like
  # `define_example_method :it` or `define_example_group_method :describe`.
  #
  # Gem lookup uses the downcased first namespace component so that
  # `RSpec::Core::ExampleGroup` correctly finds the `rspec-core` gem
  # rather than trying the broken underscore form `r_spec`.
  class DocExtractor
    def initialize(root_path)
      @root_path = root_path
      @cache     = {}
    end

    # Returns { file:, line: } for the first assignment of ivar_name (@foo = ...)
    # in any source file belonging to the given type's gem or project.
    def find_ivar_in_type(type, ivar_name)
      cache_key = "ivar:#{type}##{ivar_name}"
      return @cache[cache_key] if @cache.key?(cache_key)

      @cache[cache_key] = begin
        escaped = Regexp.escape(ivar_name)
        pattern = /#{escaped}\s*=/
        hint    = type.split("::").first.to_s.downcase

        gem_dirs_for(hint).each do |gem_dir|
          Dir.glob("#{gem_dir}/lib/**/*.rb").sort.each do |file|
            line = first_line_matching(file, pattern)
            return { file: file, line: line } if line
          end
        end

        %w[lib app spec test].each do |subdir|
          dir = File.join(@root_path, subdir)
          next unless File.directory?(dir)
          Dir.glob("#{dir}/**/*.rb").sort.each do |file|
            line = first_line_matching(file, pattern)
            return { file: file, line: line } if line
          end
        end

        nil
      end
    rescue
      nil
    end

    # Returns { file: absolute_path, line: integer } for a class/module definition.
    def find_constant_source(type)
      cache_key = "const_loc:#{type}"
      return @cache[cache_key] if @cache.key?(cache_key)

      @cache[cache_key] = find_constant_location(type)
    rescue
      nil
    end

    # Returns markdown docs for a class/module/constant.
    # When there is a YARD comment above the definition, renders it.
    # When there is no comment, falls back to showing the declaration line itself.
    def extract_for_constant(type)
      cache_key = "const_doc:#{type}"
      return @cache[cache_key] if @cache.key?(cache_key)

      @cache[cache_key] = begin
        loc = find_constant_location(type)
        if loc
          raw = read_comments(loc[:file], loc[:line])

          if raw.empty?
            decl = declaration_line(loc[:file], loc[:line])
            decl ? "```ruby\n#{decl}\n```" : nil
          else
            render(raw)
          end
        end
      end
    rescue
      nil
    end

    # Returns hover markdown for a known file+line (used as fallback when
    # find_constant_location cannot locate the constant via gem-hint scanning).
    def extract_for_location(loc)
      return nil unless loc

      raw = read_comments(loc[:file], loc[:line])
      if raw.empty?
        decl = declaration_line(loc[:file], loc[:line])
        decl ? "```ruby\n#{decl}\n```" : nil
      else
        render(raw)
      end
    rescue
      nil
    end

    # Returns { file: absolute_path, line: integer } or nil.
    def find_source(type, method_name)
      cache_key = "loc:#{type}##{method_name}"
      return @cache[cache_key] if @cache.key?(cache_key)

      @cache[cache_key] = find_location(type, method_name)
    rescue
      nil
    end

    # Returns a markdown string with the doc comment, or nil.
    def extract(type, method_name)
      cache_key = "doc:#{type}##{method_name}"
      return @cache[cache_key] if @cache.key?(cache_key)

      @cache[cache_key] = begin
        loc = find_location(type, method_name)
        if loc
          raw = read_comments(loc[:file], loc[:line])
          raw.empty? ? nil : render(raw)
        else
          extract_via_ri(type, method_name)
        end
      end
    rescue
      nil
    end

    private

    def find_constant_location(type)
      parts   = type.delete_prefix("::").split("::")
      name    = parts.last
      hint    = parts.first.to_s.downcase
      escaped = Regexp.escape(name)
      target  = parts.join("::")

      # Gem files: fast single-line regex scan.
      # Gem source is usually well-structured (one class per file, inline namespaces),
      # so the regex false-positive risk is low and parsing every gem file is too slow.
      gem_pattern = /^\s*(?:(?:class|module)\s+(?:\w+::)*#{escaped}\b|#{escaped}\s*=)/
      gem_dirs_for(hint).each do |gem_dir|
        Dir.glob("#{gem_dir}/lib/**/*.rb").sort.each do |file|
          line = first_line_matching(file, gem_pattern)
          return { file: file, line: line } if line
        end
      end

      # Project files: parse with Prism so we track the fully-qualified name.
      # A regex on individual lines cannot tell whether `module Restrictions` is
      # top-level or nested inside `module Routes { module Restrictions }` — only
      # a full parse can distinguish them.
      prefilter = /\b#{escaped}\b/

      %w[lib app spec test].each do |subdir|
        dir = File.join(@root_path, subdir)
        next unless File.directory?(dir)

        if parts.size > 1
          # Zeitwerk conventional path: try the direct file first.
          candidate = File.join(dir, *parts.map { |p| underscore(p) }) + ".rb"
          if File.exist?(candidate)
            line = exact_constant_line(candidate, target)
            return { file: candidate, line: line || 1 } if line
          end
          # Glob fallback with progressive namespace prefix shortening.
          # Full prefix first preserves false-positive safety for deep hierarchies.
          all_files = Dir.glob("#{dir}/**/*.rb").sort
          (parts.size - 1).downto(1) do |depth|
            intermediate = parts[0...depth].map { |p| underscore(p) }.join("/")
            all_files.each do |file|
              next unless file.include?("/#{intermediate}/") || file.end_with?("/#{intermediate}.rb")
              next unless first_line_matching(file, prefilter)
              line = exact_constant_line(file, target)
              return { file: file, line: line } if line
            end
          end
        else
          Dir.glob("#{dir}/**/*.rb").sort.each do |file|
            next unless first_line_matching(file, prefilter)
            line = exact_constant_line(file, target)
            return { file: file, line: line } if line
          end
        end
      end

      nil
    end

    # Returns the line number where +target+ (fully-qualified, e.g. "Restrictions"
    # or "Routes::Restrictions") is defined in +file+, or nil if not found.
    # Parses the file with Prism and tracks the scope stack so that a nested
    # `module Restrictions` inside `module Routes` is NOT mistaken for the
    # top-level `Restrictions` module.
    def exact_constant_line(file, target)
      source = File.read(file)
      result = Prism.parse(source)
      finder = ConstantDefinitionFinder.new(target)
      finder.visit(result.value)
      finder.line
    rescue
      nil
    end

    def underscore(str)
      str.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
         .gsub(/([a-z\d])([A-Z])/, '\1_\2')
         .downcase
    end

    def first_line_matching(file, pattern)
      File.foreach(file).with_index(1) { |l, i| return i if l.match?(pattern) }
      nil
    rescue
      nil
    end

    def declaration_line(file, line_no)
      line = File.readlines(file, chomp: true)[line_no - 1]&.strip
      return nil if line.nil? || line.empty?
      line.length > 120 ? "#{line[0..116]}..." : line
    rescue
      nil
    end

    def find_location(type, method_name)
      gem_hint = type.split("::").first.to_s.downcase

      gem_dirs_for(gem_hint).each do |gem_dir|
        Dir.glob("#{gem_dir}/lib/**/*.rb").sort.each do |file|
          line_no = find_method_line(file, method_name)
          return { file: file, line: line_no } if line_no
        end
      end

      # Fall back to project source (lib/, app/) for project-defined methods.
      %w[lib app spec test].each do |subdir|
        dir = File.join(@root_path, subdir)
        next unless File.directory?(dir)
        Dir.glob("#{dir}/**/*.rb").sort.each do |file|
          line_no = find_method_line(file, method_name)
          return { file: file, line: line_no } if line_no
        end
      end

      nil
    end

    # Searches a file for a method definition by name.
    # Matches both regular defs and DSL-style macro calls:
    #   def method_name / def self.method_name
    #   some_macro :method_name  (e.g. define_example_method :it)
    def find_method_line(file, method_name)
      escaped = Regexp.escape(method_name)
      def_re  = /\bdef\s+(?:self\.)?#{escaped}(?=[\s\(;]|\z)/
      dsl_re  = /\b\w[\w!?]*\s+:#{escaped}\s*(?:#.*)?$/

      File.foreach(file).with_index(1) do |line, i|
        stripped = line.strip
        return i if stripped.match?(def_re) || stripped.match?(dsl_re)
      end

      nil
    rescue
      nil
    end

    DIRECTIVE_RE = /^#\s*(?:rubocop:|frozen_string_literal:|typed:|encoding:|source:\/\/)/.freeze

    # Reads the contiguous comment block immediately above line_no (1-based).
    # Stops at non-comment lines and at directive comments (rubocop, sorbet typed,
    # frozen_string_literal, encoding, source://) which are never documentation.
    def read_comments(file, line_no)
      lines = File.readlines(file, chomp: true)
      block = []
      i     = line_no - 2  # one line above the target, 0-indexed

      while i >= 0
        stripped = lines[i].strip
        break unless stripped.start_with?("#")
        break if stripped.match?(DIRECTIVE_RE)
        block.unshift(stripped.sub(/^#[ \t]?/, ""))
        i -= 1
      end

      block
    end

    def gem_dirs_for(hint)
      return [] if hint.empty?

      Gem::Specification.each.filter_map do |spec|
        spec.gem_dir if spec.name.start_with?(hint) || spec.name.include?(hint)
      end
    rescue
      []
    end

    # Fetches documentation for core Ruby types (String, Integer, etc.) via the
    # `ri` tool. Used when `find_location` returns nil because the type has no
    # gem source (built-in C extension methods like String#tr, String#encode).
    def extract_via_ri(type, method_name)
      out, _err, status = Open3.capture3("ri", "--no-pager", "--format=markdown", "#{type}##{method_name}")
      return nil unless status.success?
      content = out.strip
      return nil if content.empty? || content.include?("Nothing known about")
      # Strip the "# Type#method" title — the hover panel renders its own header.
      content.sub(/\A#[^\n]+\n+/, "").strip.then { |s| s.empty? ? nil : s }
    rescue
      nil
    end

    YARD_TAG_RE = /^@(\w+)(?:\s+(.*))?$/.freeze

    # Converts a raw comment array into a markdown string.
    def render(lines)
      output = []

      lines.each do |line|
        if (m = line.match(YARD_TAG_RE))
          tag, rest = m[1], m[2].to_s.strip
          case tag
          when "param"
            name, desc = rest.split(/\s+/, 2)
            output << "**`#{name}`** — #{desc}"
          when "return"
            output << "**Returns:** #{rest}"
          when "see"
            output << "**See Also:** `#{rest}`"
          when "example"
            label = rest.empty? ? "" : " #{rest}"
            output << "**Example:**#{label}"
          when "raise", "raises"
            output << "**Raises:** `#{rest}`"
          when "deprecated"
            output << "**Deprecated.** #{rest}"
          when "note"
            output << "> #{rest}"
          when "api"
            nil
          else
            output << "_@#{tag}_ #{rest}".strip
          end
        else
          output << line
        end
      end

      result = output.join("\n").strip
      result.empty? ? nil : result
    end

    # Walks a Prism AST and records the line where +target+ is defined.
    # Tracks the full qualified name via a scope stack, so a nested
    # `module Restrictions` inside `module Routes` only matches
    # "Routes::Restrictions", never bare "Restrictions".
    class ConstantDefinitionFinder < Prism::Visitor
      attr_reader :line

      def initialize(target)
        @target = target.delete_prefix("::")
        @scope  = []
        @line   = nil
      end

      def visit_module_node(node)
        push_scope(node.constant_path.slice.delete_prefix("::"), node.location.start_line) { super }
      end

      def visit_class_node(node)
        push_scope(node.constant_path.slice.delete_prefix("::"), node.location.start_line) { super }
      end

      def visit_constant_write_node(node)
        fqn = (@scope + [node.name.to_s]).join("::")
        @line ||= node.location.start_line if fqn == @target
        super
      end

      private

      def push_scope(name, start_line)
        @scope.push(name)
        @line ||= start_line if @scope.join("::") == @target
        yield
        @scope.pop
      end
    end
  end
end
