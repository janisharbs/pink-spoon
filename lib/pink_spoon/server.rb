# frozen_string_literal: true

require "json"
require "prism"
require_relative "rbi_index"
require_relative "constant_resolver"
require_relative "definition_finder"

module PinkSpoon
  # JSON-RPC 2.0 server over stdin/stdout.
  # Implements only initialize, textDocument/definition, and textDocument/hover.
  # Every other request gets a null result so clients don't hang.
  class Server
    def initialize
      @rbi_index        = nil  # built lazily after initialize gives us the project root
      @constant_resolver = nil
      @definition_finder = nil
    end

    def run
      $stdout.sync = true
      $stderr.sync = true

      loop do
        header = read_header
        break unless header

        length = header[/Content-Length:\s*(\d+)/i, 1]&.to_i
        next unless length&.positive?

        body = $stdin.read(length)
        next unless body

        request = JSON.parse(body, symbolize_names: true)
        handle(request)
      end
    end

    private

    # ------------------------------------------------------------------
    # Request routing
    # ------------------------------------------------------------------

    def handle(req)
      id     = req[:id]
      method = req[:method]

      case method
      when "initialize"
        on_initialize(id, req[:params])
      when "initialized"
        # notification, no response needed
      when "shutdown"
        write_response(id, nil)
      when "exit"
        exit(0)
      when "textDocument/definition"
        write_response(id, on_definition(req[:params]))
      when "textDocument/diagnostic"
        write_response(id, { kind: "full", items: [] })
      when "textDocument/hover"
        write_response(id, on_hover(req[:params]))
      else
        # Return null for anything we don't handle so the client moves on.
        write_response(id, nil) if id
      end
    rescue => e
      $stderr.puts "[pink-spoon] error handling #{req[:method]}: #{e.class}: #{e.message}"
      $stderr.puts e.backtrace.first(10).join("\n")
      write_error(id, -32_603, e.message) if id
    end

    # ------------------------------------------------------------------
    # Handlers
    # ------------------------------------------------------------------

    def on_initialize(id, params)
      root_uri = params&.dig(:rootUri) || params&.dig(:rootPath)
      root_path = root_uri&.delete_prefix("file://") || Dir.pwd

      @rbi_index         = RbiIndex.new(root_path)
      @constant_resolver = ConstantResolver.new(root_path, @rbi_index)
      @definition_finder = DefinitionFinder.new(root_path)

      write_response(id, {
        capabilities: {
          definitionProvider: true,
          hoverProvider:      true,
        },
        serverInfo: { name: "pink-spoon", version: "0.1.0" },
      })
    end

    def on_definition(params)
      return nil unless @rbi_index

      file = uri_to_path(params.dig(:textDocument, :uri))
      line = params.dig(:position, :line)
      col  = params.dig(:position, :character)

      resolved = @constant_resolver.resolve_at(file, line, col)
      if resolved
        location = @definition_finder.find(resolved[:type], resolved[:method])
        return location_response(location[:file], location[:line]) if location
      end

      local_variable_definition(file, line, col)
    rescue
      nil
    end

    def on_hover(params)
      return nil unless @rbi_index

      file   = uri_to_path(params.dig(:textDocument, :uri))
      line   = params.dig(:position, :line)
      col    = params.dig(:position, :character)

      resolved = @constant_resolver.resolve_at(file, line, col)
      return nil unless resolved

      sig = @rbi_index.signature_for(resolved[:type], resolved[:method])
      return nil unless sig

      {
        contents: {
          kind:  "markdown",
          value: "```ruby\n#{sig}\n```",
        },
      }
    end

    def local_variable_definition(file, lsp_line, col)
      return nil unless file && File.exist?(file)

      result = Prism.parse_file(file)
      return nil unless result.success?

      prism_line = lsp_line + 1
      var_node   = CursorLocalVarFinder.new(prism_line, col).tap { |f| f.visit(result.value) }.result
      return nil unless var_node

      decl_line = LocalVarDeclarationFinder.new(var_node.name.to_s, prism_line).tap { |f| f.visit(result.value) }.line
      return nil unless decl_line

      location_response(file, decl_line)
    rescue
      nil
    end

    def location_response(file, line)
      {
        uri:   path_to_uri(file),
        range: {
          start: { line: line - 1, character: 0 },
          end:   { line: line - 1, character: 0 },
        },
      }
    end

    # ------------------------------------------------------------------
    # Protocol helpers
    # ------------------------------------------------------------------

    def read_header
      lines = []
      loop do
        line = $stdin.gets
        return nil if line.nil?
        break if line.strip.empty?
        lines << line.strip
      end
      lines.empty? ? nil : lines.join("\n")
    end

    def write_response(id, result)
      return unless id
      body = JSON.generate({ jsonrpc: "2.0", id: id, result: result })
      $stdout.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    end

    def write_error(id, code, message)
      body = JSON.generate({
        jsonrpc: "2.0",
        id:      id,
        error:   { code: code, message: message },
      })
      $stdout.write("Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    end

    def uri_to_path(uri)
      uri&.delete_prefix("file://")
    end

    def path_to_uri(path)
      "file://#{path}"
    end
  end

  # Finds the LocalVariableReadNode whose source range covers the given cursor.
  class CursorLocalVarFinder < Prism::Visitor
    attr_reader :result

    def initialize(line, col)
      @line = line
      @col  = col
    end

    def visit_local_variable_read_node(node)
      loc = node.location
      if loc.start_line == @line &&
         loc.start_column <= @col &&
         loc.end_column   >  @col
        @result = node
      end
      super
    end
  end

  # Finds the line where a local variable was last declared (parameter or
  # assignment) before a given line number.
  class LocalVarDeclarationFinder < Prism::Visitor
    def initialize(var_name, before_line)
      @var_name    = var_name
      @before_line = before_line
      @candidates  = []
    end

    def line
      @candidates.last
    end

    def visit_local_variable_write_node(node)          = record(node) || super
    def visit_local_variable_operator_write_node(node) = record(node) || super
    def visit_local_variable_or_write_node(node)       = record(node) || super
    def visit_local_variable_and_write_node(node)      = record(node) || super
    def visit_required_parameter_node(node)            = record(node) || super
    def visit_optional_parameter_node(node)            = record(node) || super
    def visit_rest_parameter_node(node)                = record(node) || super
    def visit_keyword_rest_parameter_node(node)        = record(node) || super
    def visit_block_parameter_node(node)               = record(node) || super
    def visit_required_keyword_parameter_node(node)    = record(node) || super
    def visit_optional_keyword_parameter_node(node)    = record(node) || super

    private

    def record(node)
      return unless node.name.to_s == @var_name
      line_no = node.location.start_line
      @candidates << line_no if line_no <= @before_line
    end
  end
end
