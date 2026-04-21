# AGENTS.md — Agent Working Guidelines for gitlab-ci.nix

## Project Overview

`gitlab-ci.nix` is a Nix flake that generates `.gitlab-ci.yml` from a flake's outputs
(packages, checks, devShells, apps, nixosConfigurations, darwinConfigurations, templates)
with automatic dependency tracking via `needs:` directives.

Usage: `nix run .#gitlab-ci > .gitlab-ci.yml`

## Shared Guidelines

- Always use Nix flakes. No `default.nix` / `shell.nix` patterns.
- Never edit `/nix/store` directly.
- Never run `nix flake update` without explicit user instruction.
- Never use `home-manager`, `flake.parts`, or `flake-utils`.
- All changes must pass `nix flake check` before committing.
- Regenerate `.gitlab-ci.yml` after any change that affects generator output:
  `nix run .#gitlab-ci > .gitlab-ci.yml`

## Architecture

### Pipeline stages

```
nix flake show --json    →  OUTPUTS_JSON (discovery)
       ↓
gitlab-ci-deps.nix       →  drvkeys.json (Nix eval: keys + transitive deps)
       ↓
jq pipeline              →  attrmap.json (key-to-job mapping, needs resolution)
       ↓
gitlab-ci-generator.nix  →  CONFIG_JSON (Nix eval: job definitions, stages, overlay)
       ↓
yq-go                    →  .gitlab-ci.yml (YAML output)
```

### Key files

| File | Role |
|------|------|
| `gitlab-ci.nix` | Shell script entry point — orchestrates the pipeline |
| `gitlab-ci-deps.nix` | Pure Nix — reads flake, computes drv keys and transitive deps via BFS |
| `gitlab-ci-generator.nix` | Pure Nix — takes attrmap JSON, produces GitLab CI job definitions |
| `gitlab-ci-attrmap.nix` | **DEAD CODE** — superseded by jq pipeline, not imported anywhere |
| `test/default.nix` | Test suite — local fixtures, integration tests, generator tests |

### Dependency resolution

1. `gitlab-ci-deps.nix` reads `.drv` files via `builtins.readFile` and regex-extracts
   immediate dependency store paths.
2. BFS traversal (configurable depth, default 5) collects transitive deps.
3. The jq pipeline in `gitlab-ci.nix` builds a KEY_TO_JOB priority map and resolves
   raw drv keys to job names (`packages:foo`, `checks:bar`, etc.).
4. Priority ordering ensures canonical names win when multiple jobs share a drv key
   (e.g., `packages:default` wins over `packages:myapp` when they point to the same drv).

### User customization

Consumers define `flake.gitlab` as an overlay function that receives the generated
config and returns a modified version. This is a non-standard flake output —
`nix flake check` will warn `unknown flake output 'gitlab'`. This is expected.

## Improvement Backlog

The following items were identified during review. Discuss with the team before
implementing — not all need to be done, and some involve tradeoffs.

### #1 — Delete dead code: `gitlab-ci-attrmap.nix`
**Severity:** Low | **Effort:** Trivial
- Status: Pending
- `gitlab-ci-attrmap.nix` is not imported anywhere in the project.
- It was superseded by the jq pipeline in `gitlab-ci.nix` and the rewritten
  `gitlab-ci-deps.nix`.
- Action: Delete the file. No other changes needed.

### #2 — Fix `builtins.getFlake "nixpkgs"` in deps.nix
**Severity:** Low | **Effort:** Small
- Status: Pending
- `gitlab-ci-deps.nix` line 9: `lib = (builtins.getFlake "nixpkgs").lib;`
- This fetches nixpkgs from the registry, not the target flake's pin.
- The `lib` used for dependency resolution might differ from what the target
  flake actually uses.
- Action: Pass `lib` as an argument from the shell script (like generator.nix
  already does) instead of fetching it independently.

### #3 — Support multiple systems
**Severity:** Medium | **Effort:** Medium
- Status: Pending
- `flake.nix` hardcodes `system = "x86_64-linux"`. Apps and checks only work
  on that platform.
- Users on aarch64-linux or darwin cannot run the tool.
- Action: Use `lib.genAttrs` across `[ "x86_64-linux" "aarch64-linux"
  "x86_64-darwin" "aarch64-darwin" ]` for apps and checks.
- Note: The `flake-utils` library is prohibited by fleet guidelines, so this
  must be done manually or with `lib.genAttrs`.

### #4 — Switch to `writeShellApplication`
**Severity:** Low | **Effort:** Small
- Status: Pending
- `gitlab-ci.nix` uses `pkgs.writeShellScript`. `writeShellApplication` is
  preferred because it:
  - Adds `shellcheck` validation at build time
  - Provides a proper derivation with `meta` attributes
  - Fixes the `nix flake check` warning: `app lacks attribute 'meta'`
- Action: Replace `pkgs.writeShellScript` with `pkgs.writeShellApplication`.

### #5 — Improve stderr handling in shell script
**Severity:** Medium | **Effort:** Small
- Status: Pending
- `gitlab-ci.nix` line 21: `2>/dev/null` silently discards all stderr from
  `nix flake show`.
- If `nix flake show` fails (network issue, broken flake), the script continues
  with empty output and produces "Generating GitLab CI for 0 outputs..." —
  confusing for users.
- Action: Capture stderr to a temp file and display it only on failure.
  Example:
  ```bash
  OUTPUTS_JSON=$(${nix} flake show --json --allow-import-from-derivation \
    2>"$TMPDIR/flake-show.stderr") || {
    cat "$TMPDIR/flake-show.stderr" >&2
    exit 1
  }
  ```

### #6 — Relax regex hash assumption in deps.nix
**Severity:** Low | **Effort:** Trivial
- Status: Pending
- `gitlab-ci-deps.nix` line 36: regex assumes 32-character hash
  `[a-z0-9]{32}-`.
- This is current Nix behavior but not guaranteed by any spec. If Nix ever
  changes hash length (e.g., SHA-512), this breaks.
- Action: Change `{32}` to `{32,}` to accept 32+ character hashes, or use a
  more general pattern like `[a-z0-9]+-[a-zA-Z0-9._-]+\.drv`.

### #7 — Document `flake.gitlab` unknown output warning
**Severity:** Low | **Effort:** Documentation
- Status: Pending
- `nix flake check` warns: `warning: unknown flake output 'gitlab'`.
- This is expected — `gitlab` is a custom output for overlay functions.
- Action: Add a note to README.md explaining this warning is benign and
  expected.

### #8 — Document jq pipeline architecture
**Severity:** Medium | **Effort:** Documentation
- Status: Pending
- The jq pipeline in `gitlab-ci.nix` (lines 39-110) is ~70 lines of
  non-trivial logic that builds the key-to-job map, resolves dependencies,
  and formats output.
- Maintainers need fluency in both Nix and jq. The data flow between stages
  is not documented.
- Action: Add inline documentation or a `doc/architecture.md` explaining:
  - The intermediate JSON formats (drvkeys.json, attrmap.json)
  - The priority ordering logic in `buildKeyToJob`
  - How app dependency resolution differs from other categories

### #9 — Document `--allow-import-from-derivation` requirement
**Severity:** Low | **Effort:** Documentation
- Status: Pending
- `nix flake show` and the generated `flake:show` job both use
  `--allow-import-from-derivation`.
- IFD is slow and non-reproducible in some contexts. It's required by this
  tool's design (reading drv files for dependency resolution), but users
  should understand why.
- Action: Add a section to README.md explaining IFD usage and why it's
  necessary.

### #10 — Evaluate `yq-go` alternatives
**Severity:** Low | **Effort:** Small
- Status: Pending
- `yq-go` is used solely for JSON-to-YAML conversion (line 136). It's a
  heavy dependency for a format conversion.
- Alternatives: `remarshal` (lighter), a pure jq YAML filter (limited), or
  `nix eval` with transformation.
- Action: Evaluate whether a lighter alternative produces correct YAML for
  GitLab CI configs. If yq-go is the only reliable option, document the
  rationale.
