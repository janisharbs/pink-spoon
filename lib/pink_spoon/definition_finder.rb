# frozen_string_literal: true

require "prism"

module PinkSpoon
  # Maps a fully-qualified type + method name to a source file and line number
  # inside the installed gem.
  #
  # Strategy:
  #   1. Convert the type name to a likely gem name (heuristic + Bundler lookup).
  #   2. Find the gem's source directory via Gem::Specification.
  #   3. Convert the type to a file path (Prometheus::Client::Gauge → prometheus/client/gauge.rb).
  #   4. Parse that file with Prism and find the def line.
  #   5. If not found in the direct file, walk parent classes via Prism.
  class DefinitionFinder
    def initialize(root_path)
      @root_path = root_path
      setup_bundler
    end

    # Returns { file: absolute_path, line: integer } or nil.
    def find(type, method_name)
      return nil unless type && method_name

      candidates = candidate_files(type)
      candidates.each do |file|
        next unless File.exist?(file)
        line = method_line(file, method_name.to_s)
        return { file: file, line: line } if line
      end

      nil
    end

    private

    def setup_bundler
      gemfile = File.join(@root_path, "Gemfile")
      return unless File.exist?(gemfile)

      # Load Bundler's gem paths without clobbering the current environment.
      require "bundler"
      Bundler.load.specs  # warm the spec cache
    rescue => e
      $stderr.puts "[pink-spoon] Bundler setup skipped: #{e.message}"
    end

    # ------------------------------------------------------------------
    # Build a list of candidate source files for the given type.
    # ------------------------------------------------------------------
    def candidate_files(type)
      parts = type.delete_prefix("::").split("::")

      files = []

      parts.length.downto(1) do |depth|
        tail = parts.last(depth)

        # Generate two suffix variants: standard underscore and a form where the
        # first component is simply lowercased (handles acronyms like RSpec → rspec
        # vs the incorrect underscore form r_spec).
        suffixes = [
          tail.map { |p| underscore(p) }.join("/") + ".rb",
          ([tail.first.downcase] + tail.drop(1).map { |p| underscore(p) }).join("/") + ".rb",
        ].uniq

        # Use both underscore and plain-downcase as gem hints for the same reason.
        gem_hints = [underscore(parts.first), parts.first.downcase].uniq

        gem_hints.each do |hint|
          gem_dirs_for(hint).each do |gem_dir|
            suffixes.each do |suffix|
              files << File.join(gem_dir, "lib", suffix)
              files << File.join(gem_dir, suffix)
            end
          end
        end

        # Broader fallback: try all gem dirs.
        all_gem_dirs.each do |gem_dir|
          suffixes.each do |suffix|
            files << File.join(gem_dir, "lib", suffix)
          end
        end
      end

      files.uniq
    end

    # Gem dirs whose name starts with the hint (e.g. "prometheus" → prometheus-client-*).
    def gem_dirs_for(hint)
      Gem::Specification.each.filter_map do |spec|
        spec.gem_dir if spec.name.start_with?(hint) || spec.name.include?(hint)
      end
    rescue
      []
    end

    def all_gem_dirs
      @all_gem_dirs ||= Gem::Specification.map(&:gem_dir)
    rescue
      []
    end

    # ------------------------------------------------------------------
    # Find the line number of `def method_name` inside a Ruby file.
    # ------------------------------------------------------------------
    def method_line(file, method_name)
      result = Prism.parse_file(file)
      finder = DefFinder.new(method_name)
      finder.visit(result.value)
      finder.line
    rescue
      nil
    end

    def underscore(str)
      str
        .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
        .gsub(/([a-z\d])([A-Z])/, '\1_\2')
        .downcase
        .tr("-", "_")
    end

    # ------------------------------------------------------------------
    # Finds the line of `def <name>` in a parsed AST.
    # ------------------------------------------------------------------
    class DefFinder < Prism::Visitor
      attr_reader :line

      def initialize(method_name)
        @method_name = method_name
        @line        = nil
      end

      def visit_def_node(node)
        if node.name.to_s == @method_name
          @line ||= node.location.start_line
        end
        super
      end
    end
  end
end
