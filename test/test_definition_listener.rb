# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "prism"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "pink_spoon/rbi_index"
require "pink_spoon/constant_resolver"

module RubyLsp
  module Interface
    LocationLink = Struct.new(:target_uri, :target_range, :target_selection_range, keyword_init: true) unless const_defined?(:LocationLink, false)
    Range        = Struct.new(:start, :end,     keyword_init: true) unless const_defined?(:Range, false)
    Position     = Struct.new(:line, :character, keyword_init: true) unless const_defined?(:Position, false)
  end
end

require "ruby_lsp/pink_spoon/definition_listener"

class TestDefinitionListener < Minitest::Test
  FakeDispatcher = Class.new do
    def register(_listener, *); end
  end

  FakeBuilder = Class.new do
    attr_reader :response
    def initialize; @response = []; end
    def <<(item); @response << item; end
  end

  FakeNodeContext = Struct.new(:node, :nesting) do
    def instance_variable_get(key)
      key == :@nesting_nodes ? nesting : super
    end
  end

  FakeRbiIndex = Struct.new(:const_locations) do
    def const_source_for(type); const_locations[type]; end
    def rbi_location_for(_, _); nil; end
    def return_type_for(_, _); nil; end
    def mixins_for(_); []; end
  end

  def setup
    @dir        = Dir.mktmpdir
    @dispatcher = FakeDispatcher.new
    @resolver   = PinkSpoon::ConstantResolver.new(@dir, FakeRbiIndex.new({}))
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  # -- lexical_candidates ---------------------------------------------------

  def test_lexical_candidates_nil_nesting_returns_bare
    listener   = make_listener(FakeNodeContext.new(nil, nil), FakeRbiIndex.new({}))
    candidates = listener.send(:lexical_candidates, "Worker", nil)
    assert_equal ["Worker"], candidates
  end

  def test_lexical_candidates_empty_nesting_returns_bare
    listener   = make_listener(FakeNodeContext.new(nil, []), FakeRbiIndex.new({}))
    candidates = listener.send(:lexical_candidates, "Worker", [])
    assert_equal ["Worker"], candidates
  end

  def test_lexical_candidates_orders_innermost_first
    source  = "module Acme; module Billing; module Reports; class Processor; end; end; end; end"
    nesting = extract_nesting(Prism.parse(source).value)

    listener   = make_listener(FakeNodeContext.new(nil, nesting), FakeRbiIndex.new({}))
    candidates = listener.send(:lexical_candidates, "Worker", nesting)

    assert_equal [
      "Acme::Billing::Reports::Processor::Worker",
      "Acme::Billing::Reports::Worker",
      "Acme::Billing::Worker",
      "Acme::Worker",
      "Worker",
    ], candidates
  end

  # -- on_constant_read_node_enter: lexical scope ---------------------------

  def test_resolves_bare_constant_using_lexical_scope
    source = <<~RUBY
      module Acme
        module Billing
          module Payments
            module Recurring
              module Jobs
                class Processor
                  Worker.enqueue
                end
              end
            end
          end
        end
      end
    RUBY

    tree       = Prism.parse(source).value
    nesting    = extract_nesting(tree)
    const_node = find_const_node(tree, "Worker")

    index = FakeRbiIndex.new({
      "Acme::Billing::Payments::Recurring::Jobs::Worker" => { file: "/app/worker.rb", line: 10 },
    })

    builder  = FakeBuilder.new
    listener = make_listener(FakeNodeContext.new(const_node, nesting), index, builder)
    listener.on_constant_read_node_enter(const_node)

    assert_equal 1, builder.response.size
    assert_equal "file:///app/worker.rb", builder.response.first.target_uri
  end

  def test_does_not_pick_wrong_top_level_constant_when_nested_exists
    source = <<~RUBY
      module Acme
        module Billing
          module Reports
            class Processor
              Worker.enqueue
            end
          end
        end
      end
    RUBY

    tree       = Prism.parse(source).value
    nesting    = extract_nesting(tree)
    const_node = find_const_node(tree, "Worker")

    index = FakeRbiIndex.new({
      "Worker"                          => { file: "/wrong/worker.rb", line: 1 },
      "Acme::Billing::Reports::Worker"  => { file: "/correct/worker.rb", line: 5 },
    })

    builder  = FakeBuilder.new
    listener = make_listener(FakeNodeContext.new(const_node, nesting), index, builder)
    listener.on_constant_read_node_enter(const_node)

    assert_equal 1, builder.response.size
    assert_equal "file:///correct/worker.rb", builder.response.first.target_uri
  end

  def test_falls_back_to_bare_constant_when_no_nested_match
    tree       = Prism.parse("Worker.enqueue").value
    const_node = find_const_node(tree, "Worker")

    index = FakeRbiIndex.new({
      "Worker" => { file: "/somewhere/worker.rb", line: 3 },
    })

    builder  = FakeBuilder.new
    listener = make_listener(FakeNodeContext.new(const_node, [tree]), index, builder)
    listener.on_constant_read_node_enter(const_node)

    assert_equal 1, builder.response.size
    assert_equal "file:///somewhere/worker.rb", builder.response.first.target_uri
  end

  def test_pushes_nothing_when_constant_not_in_index
    tree       = Prism.parse("UnknownWorker").value
    const_node = find_const_node(tree, "UnknownWorker")

    index    = FakeRbiIndex.new({})
    builder  = FakeBuilder.new
    listener = make_listener(FakeNodeContext.new(const_node, [tree]), index, builder)
    listener.on_constant_read_node_enter(const_node)

    assert_empty builder.response
  end

  private

  def make_listener(ctx, index, builder = FakeBuilder.new)
    RubyLsp::PinkSpoon::DefinitionListener.new(
      builder,
      "file:///fake_uri",
      ctx,
      @dispatcher,
      @resolver,
      index,
    )
  end

  def extract_nesting(tree)
    nesting = [tree]
    collect_module_class_nodes(tree, nesting)
    nesting
  end

  def collect_module_class_nodes(node, acc)
    node.child_nodes.compact.each do |child|
      if child.is_a?(Prism::ModuleNode) || child.is_a?(Prism::ClassNode)
        acc << child
        collect_module_class_nodes(child, acc)
      else
        collect_module_class_nodes(child, acc)
      end
    end
  end

  def find_const_node(tree, name)
    found = nil
    walk = lambda do |node|
      return unless node.is_a?(Prism::Node)
      if node.is_a?(Prism::ConstantReadNode) && node.name.to_s == name
        found = node
        return
      end
      node.child_nodes.compact.each { |c| walk.call(c) }
    end
    walk.call(tree)
    found
  end
end
