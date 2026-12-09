# Recipes (saved chains of steps)

Scrunch does not save ordered lists of steps (resize, convert, shrink, rename, move) as a
recipe to run from the capsule, a folder or the drop zone.

## Why this is out of scope

A recipe is a small workflow language: it needs an editor, step ordering, per-step settings,
and a way to run, debug and name each recipe. That is the kind of power-user surface the
product bar rules out: Scrunch stays as simple as competitors (#211). macOS already has a tool
for chaining steps, Shortcuts; people who want a pipeline can build it there.

A watched folder may still carry its own preset or output format (#144, re-scoped); that is
one choice per folder, not a recipe.

## Prior requests

- #143: "Chain steps into a saved recipe"
