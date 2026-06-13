# frozen_string_literal: true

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

      # Matches class/module definitions AND constant value assignments.
      # e.g.  class Formatters, module Core, SOME_CONST = "value"
      pattern = /^\s*(?:(?:class|module)\s+(?:\w+::)*#{escaped}\b|#{escaped}\s*=)/

      gem_dirs_for(hint).each do |gem_dir|
        Dir.glob("#{gem_dir}/lib/**/*.rb").sort.each do |file|
          line = first_line_matching(file, pattern)
          return { file: file, line: line } if line
        end
      end

      # For project files: try the conventional Zeitwerk path first so that a
      # fully-qualified type like Acme::Billing::Worker resolves directly to
      # lib/acme/billing/worker.rb rather than returning the first alphabetical
      # match from a glob (which may be an unrelated class with the same name).
      %w[lib app spec test].each do |subdir|
        dir = File.join(@root_path, subdir)
        next unless File.directory?(dir)

        if parts.size > 1
          candidate = File.join(dir, *parts.map { |p| underscore(p) }) + ".rb"
          if File.exist?(candidate)
            line = first_line_matching(candidate, pattern)
            return { file: candidate, line: line || 1 } if line
          end
          # Glob fallback: require the file path to contain the full
          # intermediate namespace so that lib/nexus/au/.../download.rb is
          # not returned when looking for Nexus::Gb::Bacs::Form3::Retrievals::Download.
          # Also accepts a single-file namespace (lib/my_gem.rb for MyGem::Foo).
          intermediate = parts[0..-2].map { |p| underscore(p) }.join("/")
          Dir.glob("#{dir}/**/*.rb").sort.each do |file|
            next unless file.include?("/#{intermediate}/") || file.end_with?("/#{intermediate}.rb")
            line = first_line_matching(file, pattern)
            return { file: file, line: line } if line
          end
        else
          Dir.glob("#{dir}/**/*.rb").sort.each do |file|
            line = first_line_matching(file, pattern)
            return { file: file, line: line } if line
          end
        end
      end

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

    # Reads the contiguous comment block immediately above line_no (1-based).
    def read_comments(file, line_no)
      lines = File.readlines(file, chomp: true)
      block = []
      i     = line_no - 2  # one line above the target, 0-indexed

      while i >= 0
        stripped = lines[i].strip
        break unless stripped.start_with?("#")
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
  end
end
