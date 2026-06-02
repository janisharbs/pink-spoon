# pink-spoon

[![Gem Version](https://badge.fury.io/rb/pink_spoon.svg)](https://rubygems.org/gems/pink_spoon)

A [ruby-lsp](https://github.com/Shopify/ruby-lsp) addon that reads your Sorbet RBI files and brings type information into your editor.

## Features

**Hover** — shows the Sorbet sig for any method call under the cursor, including doc comments extracted from gem source. Follows `extend`/`include`/superclass chains so mixin methods resolve correctly.

**Go to definition** — jumps to the `.rbi` definition of a method, or straight to gem source when a `# source://` comment is present.

**Completion** — suggests typed methods from RBI when you have a known receiver type (`SomeClass.`), plus RSpec DSL snippets (`describe`, `it`, `let`, `before`, etc.) in spec files.

**Code lens** — adds Run / Run in watch mode lenses next to RSpec `describe`, `context`, and `it` blocks.

## Requirements

- Ruby >= 3.1
- [ruby-lsp](https://github.com/Shopify/ruby-lsp) >= 0.22
- [prism](https://github.com/ruby/prism) >= 0.24
- Sorbet RBI files under `sorbet/rbi/`

## Installation

Add to your `Gemfile`:

```ruby
gem "pink_spoon"
```

ruby-lsp auto-discovers addons in your bundle, so that's all you need. Restart the language server after bundling.

## Development setup (loading from source)

To load pink-spoon from a local checkout before publishing:

```sh
ruby /path/to/pink-spoon/bin/install-addon /path/to/your/project
```

This drops a stub into `ruby_lsp/pink_spoon/addon.rb` inside your project. The file loads the gem directly from the checkout, so edits to pink-spoon take effect after a language server restart. The stub is covered by `~/.gitignore_global` and won't appear in `git status`.

Restart the language server after installing. In Zed: `Cmd+Shift+P` → "Restart Language Server".

## How it works

On activation, pink-spoon parses every `.rbi` file under `sorbet/rbi/` with Prism. It indexes type signatures, return types, parameter types, `extend`/`include` relationships, and source locations. Hover, definition, and completion requests query this index, walking the mixin chain when a method isn't found directly on the receiver type.

## Contributing

Bug reports and pull requests are welcome.

## License

[MIT](LICENSE)
