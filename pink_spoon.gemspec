require_relative "lib/pink_spoon/version"

Gem::Specification.new do |s|
  s.name        = "pink_spoon"
  s.version     = PinkSpoon::VERSION
  s.summary     = "ruby-lsp addon: resolves types from Sorbet RBI files"
  s.description = "Augments ruby-lsp hover and go-to-definition with type information " \
                  "from sorbet/rbi/**/*.rbi. Drop it in your Gemfile and it just works."
  s.authors     = ["Jānis Harbs"]
  s.files       = Dir["lib/**/*.rb", "bin/*"]
  s.bindir      = "bin"
  s.executables = ["pink-spoon"]
  s.required_ruby_version = ">= 3.1"

  s.add_dependency "prism",    ">= 0.24"
  s.add_dependency "ruby-lsp", ">= 0.22"
end
