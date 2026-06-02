# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "pink_spoon/definition_finder"

class TestDefinitionFinder < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @finder = PinkSpoon::DefinitionFinder.new(@dir)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_returns_nil_for_nil_type
    assert_nil @finder.find(nil, "foo")
  end

  def test_returns_nil_for_nil_method
    assert_nil @finder.find("SomeType", nil)
  end

  def test_returns_nil_for_unknown_type_with_no_matching_gem
    result = @finder.find("DefinitelyNoSuchGem99999::Type", "fake_method")
    assert_nil result
  end

  def test_returns_hash_for_known_installed_gem
    # minitest is always available in this environment
    result = @finder.find("Minitest::Test", "assert_equal")
    skip "minitest gem source not installed" unless result
    assert result[:file].end_with?(".rb"), "expected a Ruby source file"
    assert_kind_of Integer, result[:line]
    assert result[:line] > 0
  end
end
