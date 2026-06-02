# Changelog

## [Unreleased]

## [0.1.0] - 2026-06-02

### Added

- **Hover** — shows the Sorbet sig for the method call under the cursor. Pulls YARD/RDoc comments from gem source and combines them with the sig. Follows `extend`/`include`/superclass chains so mixin and inherited methods resolve correctly.
- **Go to definition** — jumps to the `.rbi` definition of a method, or to gem source when a `# source://` comment is present. Also navigates local variables, instance variables, constants, `super`, and symbol-to-def.
- **Completion** — offers typed methods from RBI when the receiver type is known, plus RSpec DSL snippets (`describe`, `it`, `let`, `before`, etc.) with tab stops.
- **Code lens** — adds Run / Run in watch mode lenses next to RSpec `describe`, `context`, and `it` blocks.
- `bin/install-addon` — drop a stub into any project to load pink-spoon from a local checkout without publishing.
