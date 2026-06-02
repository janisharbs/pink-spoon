# frozen_string_literal: true

require "json"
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

      file   = uri_to_path(params.dig(:textDocument, :uri))
      line   = params.dig(:position, :line)
      col    = params.dig(:position, :character)

      resolved = @constant_resolver.resolve_at(file, line, col)
      return nil unless resolved

      location = @definition_finder.find(resolved[:type], resolved[:method])
      return nil unless location

      {
        uri:   path_to_uri(location[:file]),
        range: {
          start: { line: location[:line] - 1, character: 0 },
          end:   { line: location[:line] - 1, character: 0 },
        },
      }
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
end
