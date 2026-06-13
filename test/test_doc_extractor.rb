# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "pink_spoon/doc_extractor"

class TestDocExtractor < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    lib_dir = File.join(@dir, "lib")
    FileUtils.mkdir_p(lib_dir)

    File.write(File.join(lib_dir, "my_gem.rb"), <<~RUBY)
      module MyGem
        # A helpful class.
        # @deprecated Use Bar instead
        class Foo
          # Creates a new instance.
          # @param name [String] the name
          # @return [Foo] the instance
          def initialize(name)
            @name = name
          end

          def uncommented_method
          end
        end
      end
    RUBY

    @extractor = PinkSpoon::DocExtractor.new(@dir)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  # ----------------------------------------------------------------
  # extract (method doc comments)
  # ----------------------------------------------------------------

  def test_extract_returns_comments_above_method
    result = @extractor.extract("MyGem", "initialize")
    refute_nil result
    assert_match "Creates a new instance.", result
  end

  def test_extract_renders_param_tag
    result = @extractor.extract("MyGem", "initialize")
    refute_nil result
    assert_match "name", result
    assert_match "[String]", result
  end

  def test_extract_renders_return_tag
    result = @extractor.extract("MyGem", "initialize")
    refute_nil result
    assert_match "Returns:", result
    assert_match "[Foo]", result
  end

  def test_extract_returns_nil_when_no_comment
    result = @extractor.extract("MyGem", "uncommented_method")
    assert_nil result
  end

  def test_extract_returns_nil_for_unknown_gem
    result = @extractor.extract("DefinitelyNonExistentGem999", "anything")
    assert_nil result
  end

  def test_extract_returns_nil_for_unknown_method
    result = @extractor.extract("MyGem", "method_that_does_not_exist")
    assert_nil result
  end

  # ----------------------------------------------------------------
  # extract_for_constant (class/module doc comments)
  # ----------------------------------------------------------------

  def test_extract_for_constant_returns_comments_above_class
    result = @extractor.extract_for_constant("MyGem::Foo")
    refute_nil result
    assert_match "A helpful class.", result
  end

  def test_extract_for_constant_renders_deprecated_tag
    result = @extractor.extract_for_constant("MyGem::Foo")
    refute_nil result
    assert_match "Deprecated", result
    assert_match "Use Bar instead", result
  end

  def test_extract_for_constant_falls_back_to_declaration_when_no_comment
    dir2 = Dir.mktmpdir
    lib2 = File.join(dir2, "lib")
    FileUtils.mkdir_p(lib2)
    File.write(File.join(lib2, "plain.rb"), "class PlainClass\nend\n")
    extractor2 = PinkSpoon::DocExtractor.new(dir2)

    result = extractor2.extract_for_constant("PlainClass")
    refute_nil result
    assert_match "PlainClass", result
  ensure
    FileUtils.remove_entry(dir2)
  end

  def test_extract_for_constant_returns_nil_for_unknown
    result = @extractor.extract_for_constant("NoSuchConstant::Anywhere")
    assert_nil result
  end

  # ----------------------------------------------------------------
  # find_source (location of method def)
  # ----------------------------------------------------------------

  def test_find_source_returns_file_and_line
    loc = @extractor.find_source("MyGem", "initialize")
    refute_nil loc
    assert loc[:file].end_with?("my_gem.rb")
    assert_kind_of Integer, loc[:line]
    assert loc[:line] > 0
  end

  def test_find_source_returns_nil_for_unknown_method
    loc = @extractor.find_source("MyGem", "nonexistent_method_xyz")
    assert_nil loc
  end

  # ----------------------------------------------------------------
  # find_constant_source (location of class/module definition)
  # ----------------------------------------------------------------

  def test_find_constant_source_returns_file_and_line
    loc = @extractor.find_constant_source("MyGem::Foo")
    refute_nil loc
    assert loc[:file].end_with?("my_gem.rb")
    assert_kind_of Integer, loc[:line]
  end

  def test_find_constant_source_glob_fallback_matches_full_intermediate_path
    # Both files are inside lib/acme/ but in different sub-namespaces.
    # The glob fallback must match the full intermediate path, not just the
    # top-level dir, so that acme/au/retrievals/download.rb is not returned
    # when looking for Acme::Gb::Retrievals::Download.
    lib = File.join(@dir, "lib")

    FileUtils.mkdir_p(File.join(lib, "acme", "au", "retrievals"))
    File.write(File.join(lib, "acme", "au", "retrievals", "download.rb"), <<~RUBY)
      module Acme
        module Au
          module Retrievals
            class Download
            end
          end
        end
      end
    RUBY

    FileUtils.mkdir_p(File.join(lib, "acme", "gb", "retrievals"))
    File.write(File.join(lib, "acme", "gb", "retrievals", "download.rb"), <<~RUBY)
      module Acme
        module Gb
          module Retrievals
            class Download
            end
          end
        end
      end
    RUBY

    loc = @extractor.find_constant_source("Acme::Gb::Retrievals::Download")
    refute_nil loc
    assert_match "gb/retrievals/download.rb", loc[:file],
                 "should resolve to the gb sub-namespace, not the alphabetically-first au sub-namespace"
  end

  def test_find_constant_source_glob_fallback_respects_namespace
    # Zeitwerk path lib/acme/worker.rb doesn't exist, so we fall back to glob.
    # The glob must only scan lib/acme* and not return lib/common/worker.rb.
    lib = File.join(@dir, "lib")

    FileUtils.mkdir_p(File.join(lib, "common"))
    File.write(File.join(lib, "common", "worker.rb"), "class Worker; end\n")

    FileUtils.mkdir_p(File.join(lib, "acme"))
    File.write(File.join(lib, "acme.rb"), "module Acme\n  class Worker; end\nend\n")

    loc = @extractor.find_constant_source("Acme::Worker")
    refute_nil loc
    assert_match "acme.rb", loc[:file],
                 "glob fallback should stay within the acme namespace, not return common/worker.rb"
  end

  def test_find_constant_source_uses_namespace_to_avoid_wrong_file
    # Two files both define a class named Worker, but in different namespaces.
    # Alphabetically, acme/common/worker.rb sorts before acme/billing/payments/worker.rb,
    # so without namespace-aware resolution the wrong file would win.
    lib = File.join(@dir, "lib")

    FileUtils.mkdir_p(File.join(lib, "acme", "common"))
    File.write(File.join(lib, "acme", "common", "worker.rb"), <<~RUBY)
      module Acme
        module Common
          class Worker; end
        end
      end
    RUBY

    FileUtils.mkdir_p(File.join(lib, "acme", "billing", "payments"))
    File.write(File.join(lib, "acme", "billing", "payments", "worker.rb"), <<~RUBY)
      module Acme
        module Billing
          module Payments
            class Worker; end
          end
        end
      end
    RUBY

    loc = @extractor.find_constant_source("Acme::Billing::Payments::Worker")
    refute_nil loc
    assert_match "billing/payments/worker.rb", loc[:file],
                 "should resolve to the correct namespace, not the alphabetically-first match"
  end

  # ----------------------------------------------------------------
  # find_ivar_in_type (location of ivar assignment)
  # ----------------------------------------------------------------

  def test_find_ivar_in_type_returns_file_and_line
    loc = @extractor.find_ivar_in_type("MyGem::Foo", "@name")
    refute_nil loc
    assert loc[:file].end_with?("my_gem.rb")
    assert_kind_of Integer, loc[:line]
  end

  def test_find_ivar_in_type_returns_nil_for_missing_ivar
    loc = @extractor.find_ivar_in_type("MyGem::Foo", "@no_such_ivar")
    assert_nil loc
  end

  # ----------------------------------------------------------------
  # caching
  # ----------------------------------------------------------------

  def test_repeated_calls_return_same_result
    first  = @extractor.extract("MyGem", "initialize")
    second = @extractor.extract("MyGem", "initialize")
    assert_equal first, second
  end
end
