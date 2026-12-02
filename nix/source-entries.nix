# Every top-level entry of the repository, by regex, with its classification.
#
# `checks.<system>.source-entries` fails when a top-level entry appears that no
# pattern here matches, so the source filter in `lib.nix` cannot silently go
# stale: adding a new directory becomes a one-line decision instead of unnoticed
# store growth (or, the other way round, a needed directory quietly excluded).
#
# Two classes, one list: `kept` entries are shipped or read by the build/checks,
# `excluded` entries are deliberately dropped (documentation, dev tooling, local
# artifacts). Both are matched with `grep -E`, so anchors matter.
{
  kept = [
    "^app$"
    "^bin$"
    "^config$"
    "^config\\.ru$"
    "^db$"
    "^lib$"
    "^public$"
    "^vendor$"
    "^Rakefile$"
    "^Gemfile$"
    "^Gemfile\\.lock$"
    "^\\.ruby-version$"
    "^package(-lock)?\\.json$"
    "^biome\\.json$"
    "^\\.erb_lint\\.yml$"
    "^\\.rubocop\\.yml$"
    "^\\.rspec$"
    "^spec$"
    "^test$"
    "^perf\\.rake$"
    "^Procfile\\.dev$"
    "^mobile$"
    "^flake\\.(nix|lock)$"
    "^nix$"
  ];

  excluded = [
    # Documentation and design material (never shipped).
    "^(docs|design|desktop|charts)$"
    "^.*\\.md$"
    "^(LICENSE|pipelock\\.example\\.yaml)$"
    # CI, editor and dev-environment tooling.
    "^\\.github$"
    "^\\.devcontainer$"
    "^\\.(cursor|gemini|junie|pi)$"
    "^\\.direnv$"
    "^\\.(editorconfig|gitattributes|gitignore|coderabbit\\.yaml)$"
    "^(Dockerfile|\\.dockerignore)$"
    # Local artifacts and operator overrides.
    "^\\.env.*$"
    "^compose\\.example.*$"
    "^(storage|log|tmp|result.*)$"
    "^node_modules$"
  ];
}
