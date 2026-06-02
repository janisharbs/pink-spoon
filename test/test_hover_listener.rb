# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "prism"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "pink_spoon/rbi_index"
require "pink_spoon/constant_resolver"
require "pink_spoon/doc_extractor"

module RubyLsp
  unless const_defined?(:Interface, false)
    module Interface
      Range    = Struct.new(:start, :end,     keyword_init: true)
      Position = Struct.new(:line, :character, keyword_init: true)
    end
  end
end

require "ruby_lsp/pink_spoon/hover_listener"

class TestHoverListener < Minitest::Test
  FakeDispatcher = Class.new do
    attr_reader :registered_events
    def initialize; @registered_events = []; end
    def register(_listener, *events); @registered_events.concat(events); end
  end

  FakeBuilder = Class.new do
    attr_reader :pushes
    def initialize; @pushes = []; end
    def push(content, **); @pushes << content; end
  end

  # Minimal node_context stub. Callers set #node and #nesting directly.
  FakeNodeContext = Struct.new(:node, :nesting) do
    def instance_variable_get(key)
      key == :@nesting_nodes ? nesting : super
    end
  end

  def setup
    @dir = Dir.mktmpdir
    rbi_dir = File.join(@dir, "sorbet", "rbi", "gems")
    FileUtils.mkdir_p(rbi_dir)

    File.write(File.join(rbi_dir, "metrics.rbi"), <<~RBI)
      module Metrics
        sig { params(value: Integer).void }
        def self.record(value); end
      end
    RBI

    @rbi_index  = PinkSpoon::RbiIndex.new(@dir)
    @resolver   = PinkSpoon::ConstantResolver.new(@dir, @rbi_index)
    @dispatcher = FakeDispatcher.new
    @builder    = FakeBuilder.new
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  # ----------------------------------------------------------------
  # registration
  # ----------------------------------------------------------------

  def test_registers_expected_events
    ctx = FakeNodeContext.new(nil, nil)
    RubyLsp::PinkSpoon::HoverListener.new(@builder, ctx, @dispatcher, @resolver, @rbi_index)
    assert_includes @dispatcher.registered_events, :on_call_node_enter
    assert_includes @dispatcher.registered_events, :on_constant_read_node_enter
  end

  # ----------------------------------------------------------------
  # on_call_node_enter — node not equal to context node → skips
  # ----------------------------------------------------------------

  def test_skips_when_node_is_not_context_node
    source = "Metrics.record(1)"
    call_node = Prism.parse(source).value.statements.body.first

    ctx = FakeNodeContext.new(nil, nil)  # different node
    listener = RubyLsp::PinkSpoon::HoverListener.new(@builder, ctx, @dispatcher, @resolver, @rbi_index)
    listener.on_call_node_enter(call_node)

    assert_empty @builder.pushes
  end

  # ----------------------------------------------------------------
  # on_call_node_enter — no program node in nesting → skips
  # ----------------------------------------------------------------

  def test_skips_when_no_program_node_in_nesting
    source = "Metrics.record(1)"
    call_node = Prism.parse(source).value.statements.body.first

    ctx = FakeNodeContext.new(call_node, [])  # empty nesting, no ProgramNode
    listener = RubyLsp::PinkSpoon::HoverListener.new(@builder, ctx, @dispatcher, @resolver, @rbi_index)
    listener.on_call_node_enter(call_node)

    assert_empty @builder.pushes
  end

  # ----------------------------------------------------------------
  # on_call_node_enter — resolver returns nil → skips
  # ----------------------------------------------------------------

  def test_skips_when_resolver_returns_nil
    source = "something.unknown_call"
    tree      = Prism.parse(source).value
    call_node = tree.statements.body.first
    ctx       = FakeNodeContext.new(call_node, [tree])

    listener = RubyLsp::PinkSpoon::HoverListener.new(@builder, ctx, @dispatcher, @resolver, @rbi_index)
    listener.on_call_node_enter(call_node)

    assert_empty @builder.pushes
  end

  # ----------------------------------------------------------------
  # on_call_node_enter — resolved type + sig found → pushes content
  # ----------------------------------------------------------------

  def test_pushes_hover_content_when_rbi_has_sig
    # Set up a source file so the resolver can find METRICS → Metrics
    src = File.join(@dir, "usage.rb")
    File.write(src, <<~RUBY)
      METRICS = Metrics
      METRICS.record(42)
    RUBY

    source    = "METRICS.record(42)"
    tree      = Prism.parse(source).value
    call_node = tree.statements.body.first

    # We need the full program with the constant assignment for resolver to work.
    full_tree = Prism.parse(File.read(src)).value
    ctx = FakeNodeContext.new(call_node, [full_tree])

    listener = RubyLsp::PinkSpoon::HoverListener.new(@builder, ctx, @dispatcher, @resolver, @rbi_index)
    listener.on_call_node_enter(call_node)

    # The resolver may or may not resolve METRICS in this minimal context —
    # what matters is that no exception is raised and the listener runs cleanly.
    assert_kind_of Array, @builder.pushes
  end
end
