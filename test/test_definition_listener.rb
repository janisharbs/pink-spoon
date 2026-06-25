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

  FakeNodeContext = Struct.new(:node, :nesting, :parent) do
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

  FakeDocExtractor = Class.new do
    def initialize(constant_sources: {}, exact_lines: {})
      @constant_sources = constant_sources
      @exact_lines      = exact_lines
    end

    def find_constant_source(type)    = @constant_sources[type]
    def exact_constant_line(file, t)  = @exact_lines[[file, t]]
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

  # -- on_constant_read_node_enter: leading constant of a :: path ------------

  # Tapioca sometimes generates a `source://` comment pointing to the wrong
  # file (e.g. pointing the Routes::Restrictions namespace file instead of the
  # real Restrictions::CreditorRestrictor service file). The fix: verify the
  # RBI candidate actually defines the full constant path before trusting it;
  # if not, fall through to doc_extractor which scans the project properly.
  def test_rejects_wrong_rbi_for_leading_constant_and_uses_doc_extractor
    source = <<~RUBY
      module Routes
        class Controller
          Restrictions::CreditorRestrictor.new
        end
      end
    RUBY

    tree      = Prism.parse(source).value
    nesting   = extract_nesting(tree)
    path_node = find_const_path_node(tree, "Restrictions::CreditorRestrictor")
    node      = path_node.parent  # ConstantReadNode(:Restrictions)

    routes_file  = "/app/routes/restrictions/index.rb"
    correct_file = "/app/services/restrictions/creditor_restrictor.rb"

    # RBI has a wrong source_location for the class — points to the namespace
    # file rather than the actual implementation.
    index = FakeRbiIndex.new({
      "Restrictions::CreditorRestrictor" => { file: routes_file, line: 2 },
    })

    doc = FakeDocExtractor.new(
      constant_sources: {
        "Restrictions::CreditorRestrictor" => { file: correct_file, line: 3 },
      },
      exact_lines: {
        # Routes file only defines Routes::Restrictions, not the class
        [correct_file, "Restrictions::CreditorRestrictor"] => 3,
        [correct_file, "Restrictions"]                     => 1,
      },
    )

    builder  = FakeBuilder.new
    ctx      = FakeNodeContext.new(node, nesting, path_node)
    listener = make_listener(ctx, index, builder, doc)
    listener.on_constant_read_node_enter(node)

    assert_equal 1, builder.response.size
    assert_equal "file://#{correct_file}", builder.response.first.target_uri
  end

  # When the class is defined with an inline namespace (`class Foo::Bar` rather
  # than `module Foo; class Bar`), exact_constant_line for "Foo" returns nil.
  # We should still navigate to the file (line 1) rather than skipping it.
  def test_navigates_to_correct_file_when_bare_name_has_no_separate_module_declaration
    source = <<~RUBY
      module Routes
        class Controller
          Restrictions::CreditorRestrictor.new
        end
      end
    RUBY

    tree      = Prism.parse(source).value
    nesting   = extract_nesting(tree)
    path_node = find_const_path_node(tree, "Restrictions::CreditorRestrictor")
    node      = path_node.parent  # ConstantReadNode(:Restrictions)

    correct_file = "/app/services/restrictions/creditor_restrictor.rb"

    index = FakeRbiIndex.new({})

    doc = FakeDocExtractor.new(
      constant_sources: {
        "Restrictions::CreditorRestrictor" => { file: correct_file, line: 1 },
      },
      exact_lines: {
        # File defines the full path but not a standalone `module Restrictions`
        # (inline namespace: `class Restrictions::CreditorRestrictor`)
        [correct_file, "Restrictions::CreditorRestrictor"] => 1,
      },
    )

    builder  = FakeBuilder.new
    ctx      = FakeNodeContext.new(node, nesting, path_node)
    listener = make_listener(ctx, index, builder, doc)
    listener.on_constant_read_node_enter(node)

    assert_equal 1, builder.response.size
    assert_equal "file://#{correct_file}", builder.response.first.target_uri
  end

  # When Routes::Restrictions exists but Routes::Restrictions::CreditorRestrictor
  # does not, the successor filter should skip Routes::Restrictions as a candidate
  # for the bare `Restrictions` name and prefer the top-level Restrictions module.
  def test_successor_filter_skips_namespace_that_lacks_the_child_constant
    source = <<~RUBY
      module Routes
        class Controller
          Restrictions::CreditorRestrictor.new
        end
      end
    RUBY

    tree      = Prism.parse(source).value
    nesting   = extract_nesting(tree)
    path_node = find_const_path_node(tree, "Restrictions::CreditorRestrictor")
    node      = path_node.parent  # ConstantReadNode(:Restrictions)

    routes_file  = "/app/routes/restrictions/index.rb"
    correct_file = "/app/services/restrictions/creditor_restrictor.rb"

    # RBI knows about Routes::Restrictions and the class, but points the class
    # to the wrong file. Nothing known about Routes::Restrictions::CreditorRestrictor.
    index = FakeRbiIndex.new({
      "Routes::Restrictions"             => { file: routes_file, line: 1 },
      "Restrictions::CreditorRestrictor" => { file: routes_file, line: 2 },
    })

    doc = FakeDocExtractor.new(
      constant_sources: {
        "Restrictions::CreditorRestrictor" => { file: correct_file, line: 3 },
        "Restrictions"                     => { file: correct_file, line: 1 },
      },
      exact_lines: {
        [routes_file,  "Routes::Restrictions"]             => 1,
        [correct_file, "Restrictions::CreditorRestrictor"] => 3,
        [correct_file, "Restrictions"]                     => 1,
      },
    )

    builder  = FakeBuilder.new
    ctx      = FakeNodeContext.new(node, nesting, path_node)
    listener = make_listener(ctx, index, builder, doc)
    listener.on_constant_read_node_enter(node)

    assert_equal 1, builder.response.size
    assert_equal "file://#{correct_file}", builder.response.first.target_uri
  end

  private

  def make_listener(ctx, index, builder = FakeBuilder.new, doc_extractor = nil)
    RubyLsp::PinkSpoon::DefinitionListener.new(
      builder,
      "file:///fake_uri",
      ctx,
      @dispatcher,
      @resolver,
      index,
      doc_extractor,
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

  def find_const_path_node(tree, slice)
    found = nil
    walk = lambda do |node|
      return unless node.is_a?(Prism::Node)
      if node.is_a?(Prism::ConstantPathNode) && node.slice.delete_prefix("::") == slice
        found = node
        return
      end
      node.child_nodes.compact.each { |c| walk.call(c) }
    end
    walk.call(tree)
    found
  end
end
