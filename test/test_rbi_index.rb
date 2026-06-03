# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "pink_spoon/rbi_index"

class TestRbiIndex < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    rbi_dir = File.join(@dir, "sorbet", "rbi", "gems")
    FileUtils.mkdir_p(rbi_dir)

    File.write(File.join(rbi_dir, "prometheus.rbi"), <<~RBI)
      module Prometheus
        module Client
          module Measurable
            sig { params(amount: Float).void }
            def observe(amount); end
          end

          class Metric
            sig { params(label_set: T::Hash[Symbol, String]).void }
            def init_label_set(label_set); end
          end

          class Gauge < ::Prometheus::Client::Metric
            include ::Prometheus::Client::Measurable

            sig { returns(::Prometheus::Client::Gauge) }
            def self.new; end

            sig { params(labels: T::Hash[Symbol, String]).returns(Float) }
            def get(labels); end
          end
        end
      end
    RBI

    @index = PinkSpoon::RbiIndex.new(@dir)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_finds_return_type
    type = @index.return_type_for("Prometheus::Client::Metric", "init_label_set")
    # void sig → no return type
    assert_nil type
  end

  def test_finds_sig_string
    sig = @index.signature_for("Prometheus::Client::Metric", "init_label_set")
    # The sig is the Sorbet sig block — it won't contain the method name,
    # but it should have the params.
    assert_match(/params/, sig)
    assert_match(/label_set/, sig)
  end

  def test_class_method_return_type
    type = @index.return_type_for("Prometheus::Client::Gauge", "new")
    assert_equal "::Prometheus::Client::Gauge", type
  end

  def test_unknown_type_returns_nil
    assert_nil @index.signature_for("Some::Unknown::Class", "foo")
  end

  def test_hover_content_for_returns_markdown
    content = @index.hover_content_for("Prometheus::Client::Gauge", "get")
    refute_nil content
    assert_match "Prometheus::Client::Gauge#get", content
    assert_match "```ruby", content
    assert_match "params", content
  end

  def test_hover_content_for_unknown_returns_nil
    assert_nil @index.hover_content_for("Unknown::Type", "nothing")
  end

  def test_rbi_location_for_returns_file_and_line
    loc = @index.rbi_location_for("Prometheus::Client::Gauge", "get")
    refute_nil loc
    assert loc[:file].end_with?(".rbi"), "expected an .rbi file path"
    assert_kind_of Integer, loc[:line]
    assert loc[:line] > 0
  end

  def test_rbi_location_for_unknown_returns_nil
    assert_nil @index.rbi_location_for("No::Such::Type", "gone")
  end

  def test_mixins_for_returns_parents
    parents = @index.mixins_for("Prometheus::Client::Gauge")
    assert_includes parents, "Prometheus::Client::Metric"
    assert_includes parents, "Prometheus::Client::Measurable"
  end

  def test_mixins_for_unknown_returns_empty
    assert_equal [], @index.mixins_for("Unknown::Type")
  end

  def test_params_for_extracts_typed_parameters
    params = @index.params_for("Prometheus::Client::Gauge", "get")
    refute_nil params
    assert_equal "T::Hash[Symbol, String]", params["labels"]
  end

  def test_params_for_extracts_hash_type_from_void_method
    params = @index.params_for("Prometheus::Client::Metric", "init_label_set")
    assert_equal "T::Hash[Symbol, String]", params["label_set"]
  end

  def test_methods_for_includes_own_and_inherited
    methods = @index.methods_for("Prometheus::Client::Gauge")
    assert methods.key?("get"),            "should include own method"
    assert methods.key?("init_label_set"), "should include superclass method"
    assert methods.key?("observe"),        "should include included module method"
  end

  def test_superclass_chain_resolves_sig
    sig = @index.signature_for("Prometheus::Client::Gauge", "init_label_set")
    refute_nil sig, "should find init_label_set via Metric superclass"
    assert_match "label_set", sig
  end

  def test_include_chain_resolves_sig
    sig = @index.signature_for("Prometheus::Client::Gauge", "observe")
    refute_nil sig, "should find observe via Measurable include"
    assert_match "amount", sig
  end

  def test_types_lists_indexed_types
    types = @index.types
    assert_includes types, "Prometheus::Client::Metric"
    assert_includes types, "Prometheus::Client::Gauge"
    assert_includes types, "Prometheus::Client::Measurable"
  end

  def test_const_source_for_resolves_source_uri
    # Write an RBI with a source:// comment before a module declaration.
    # We point it at minitest, which is always available in this test env.
    spec = Gem::Specification.find_all_by_name("minitest").first
    skip "minitest gem source not installed" unless spec

    target_file = File.join(spec.gem_dir, "lib", "minitest.rb")
    skip "minitest source file not found" unless File.exist?(target_file)

    rbi_dir = File.join(@dir, "sorbet", "rbi", "gems")
    File.write(File.join(rbi_dir, "minitest_source.rbi"), <<~RBI)
      # source://minitest//lib/minitest.rb#1
      module Minitest
      end
    RBI

    index = PinkSpoon::RbiIndex.new(@dir)
    loc   = index.const_source_for("Minitest")
    refute_nil loc, "expected a resolved source location"
    assert_equal target_file, loc[:file]
    assert_equal 1, loc[:line]
  end

  def test_const_source_for_unknown_returns_nil
    assert_nil @index.const_source_for("No::Such::Constant")
  end
end
