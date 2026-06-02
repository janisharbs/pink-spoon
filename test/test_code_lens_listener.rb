# frozen_string_literal: true

require "minitest/autorun"
require "prism"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

# Minimal LSP interface stubs — only defined when ruby-lsp has not already
# loaded the real LanguageServer::Protocol::Interface classes.
module RubyLsp
  unless const_defined?(:Interface, false)
    module Interface
      Range    = Struct.new(:start, :end,             keyword_init: true)
      Position = Struct.new(:line, :character,         keyword_init: true)
      CodeLens = Struct.new(:range, :command,          keyword_init: true)
      Command  = Struct.new(:title, :command, :arguments, keyword_init: true)
    end
  end
end

require "ruby_lsp/pink_spoon/code_lens_listener"

class TestCodeLensListener < Minitest::Test
  FakeDispatcher = Class.new do
    attr_reader :registered_events
    def initialize; @registered_events = []; end
    def register(_listener, *events); @registered_events.concat(events); end
  end

  FakeBuilder = Class.new do
    attr_reader :items
    def initialize; @items = []; end
    def <<(item); @items << item; self; end
  end

  FakeUri = Class.new do
    def to_s; "file:///spec/my_spec.rb"; end
  end

  def setup
    @dispatcher = FakeDispatcher.new
    @builder    = FakeBuilder.new
    @uri        = FakeUri.new
    @listener   = RubyLsp::PinkSpoon::CodeLensListener.new(@builder, @uri, @dispatcher)
  end

  def call_node_for(source)
    Prism.parse(source).value.statements.body.first
  end

  # ----------------------------------------------------------------
  # registration
  # ----------------------------------------------------------------

  def test_registers_for_call_node_enter
    assert_includes @dispatcher.registered_events, :on_call_node_enter
  end

  # ----------------------------------------------------------------
  # RSpec group / example methods produce a lens
  # ----------------------------------------------------------------

  def test_pushes_lens_for_describe_with_string
    node = call_node_for('describe "Users" do; end')
    @listener.on_call_node_enter(node)
    assert_equal 1, @builder.items.size
    lens = @builder.items.first
    assert_equal "▶ Run", lens.command.title
    assert_equal "Users", lens.command.arguments.first[:name]
  end

  def test_pushes_lens_for_it_block
    node = call_node_for('it "saves the record" do; end')
    @listener.on_call_node_enter(node)
    assert_equal 1, @builder.items.size
  end

  def test_pushes_lens_for_context_block
    node = call_node_for('context "when logged in" do; end')
    @listener.on_call_node_enter(node)
    assert_equal 1, @builder.items.size
  end

  def test_pushes_lens_for_example_block
    node = call_node_for('example "does something" do; end')
    @listener.on_call_node_enter(node)
    assert_equal 1, @builder.items.size
  end

  def test_description_falls_back_to_method_name_for_no_args
    node = call_node_for("describe do; end")
    @listener.on_call_node_enter(node)
    assert_equal 1, @builder.items.size
    assert_equal "describe", @builder.items.first.command.arguments.first[:name]
  end

  def test_description_uses_constant_name
    node = call_node_for("describe MyClass do; end")
    @listener.on_call_node_enter(node)
    assert_equal 1, @builder.items.size
    assert_equal "MyClass", @builder.items.first.command.arguments.first[:name]
  end

  # ----------------------------------------------------------------
  # non-RSpec methods and qualified calls are ignored
  # ----------------------------------------------------------------

  def test_ignores_non_rspec_method
    node = call_node_for('puts "hello"')
    @listener.on_call_node_enter(node)
    assert_empty @builder.items
  end

  def test_ignores_receiver_qualified_rspec_call
    # foo.describe — has a receiver, not bare DSL
    node = call_node_for('foo.describe "something" do; end')
    @listener.on_call_node_enter(node)
    assert_empty @builder.items
  end

  # ----------------------------------------------------------------
  # lens range is 0-based line of the node
  # ----------------------------------------------------------------

  def test_lens_range_uses_zero_based_line
    node = call_node_for('it "line one" do; end')
    @listener.on_call_node_enter(node)
    lens = @builder.items.first
    # Node is on line 1 (1-based) → range should use line 0 (0-based)
    assert_equal 0, lens.range.start.line
    assert_equal 0, lens.command.arguments.first[:line]
  end

  def test_lens_includes_uri
    node = call_node_for('it "something" do; end')
    @listener.on_call_node_enter(node)
    assert_equal "file:///spec/my_spec.rb", @builder.items.first.command.arguments.first[:uri]
  end
end
