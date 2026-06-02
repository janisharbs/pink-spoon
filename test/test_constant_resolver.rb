# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "pink_spoon/rbi_index"
require "pink_spoon/constant_resolver"

class TestConstantResolver < Minitest::Test
  # Simulates a project where:
  #   GAUGE = Hesiod.register_gauge(...).freeze
  # and the RBI index knows:
  #   Hesiod#register_gauge → returns(::Prometheus::Client::Gauge)
  def setup
    @dir = Dir.mktmpdir

    # Write an RBI file
    rbi_dir = File.join(@dir, "sorbet", "rbi", "gems")
    FileUtils.mkdir_p(rbi_dir)
    File.write(File.join(rbi_dir, "hesiod.rbi"), <<~RBI)
      module Hesiod
        sig { returns(::Prometheus::Client::Gauge) }
        def self.register_gauge(name, docstring, labels:); end
      end
    RBI

    @index    = PinkSpoon::RbiIndex.new(@dir)
    @resolver = PinkSpoon::ConstantResolver.new(@dir, @index)

    # Write a source file to resolve against
    @source_file = File.join(@dir, "gauge_usage.rb")
    File.write(@source_file, <<~RUBY)
      GAUGE = Hesiod.register_gauge("http_requests", "Total requests", labels: [:status]).freeze

      def record(status)
        GAUGE.init_label_set(status: status)
      end
    RUBY
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  # Cursor on `init_label_set` — line 3 (0-based), somewhere in the method name.
  # The call is: GAUGE.init_label_set(...)
  # GAUGE resolves via RBI chain: Hesiod.register_gauge → Gauge, .freeze → passthrough → Gauge
  def test_resolves_chained_constant_to_type
    # Line 3 (0-based) = "  GAUGE.init_label_set(status: status)"
    # Col 8 = inside "init_label_set"
    result = @resolver.resolve_at(@source_file, 3, 8)

    assert result, "expected a resolved type, got nil"
    assert_equal "Prometheus::Client::Gauge", result[:type]
    assert_equal "init_label_set",            result[:method]
  end

  def test_returns_nil_for_unresolvable_receiver
    # Line 0 has no method call on a tracked constant
    result = @resolver.resolve_at(@source_file, 0, 0)
    assert_nil result
  end

  def test_returns_nil_for_missing_file
    result = @resolver.resolve_at("/no/such/file.rb", 0, 0)
    assert_nil result
  end
end
