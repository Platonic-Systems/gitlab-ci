# gitlab-ci.nix
#
# Returns a shell script that generates .gitlab-ci.yml.
# Uses nix flake show to discover outputs, computes deps via nix-store -qR.
#
# Usage: nix run .#gitlab-ci > .gitlab-ci.yml
#
pkgs:

let
  nix = "${pkgs.nix}/bin/nix";
  nixStore = "${pkgs.nix}/bin/nix-store";
  jq = "${pkgs.jq}/bin/jq";
  realpath = "${pkgs.coreutils}/bin/realpath";
  generatorNix = ./gitlab-ci-generator.nix;
  depsNix = ./gitlab-ci-deps.nix;

in pkgs.writeShellApplication {
  name = "generate-gitlab-ci";
  text = ''
      set -euo pipefail

      SYSTEM=$(${nix} eval --raw --impure --expr 'builtins.currentSystem')
      TMPDIR=$(mktemp -d)
      trap 'rm -rf "$TMPDIR"' EXIT
      OUTPUTS_JSON=$(${nix} flake show --json --allow-import-from-derivation 2>"$TMPDIR/flake-show.stderr") || {
        cat "$TMPDIR/flake-show.stderr" >&2
        exit 1
      }

      total=$(echo "$OUTPUTS_JSON" | ${jq} -r "[.packages.\"$SYSTEM\" // {}, .checks.\"$SYSTEM\" // {}, .devShells.\"$SYSTEM\" // {}, .apps.\"$SYSTEM\" // {}, .nixosConfigurations // {}, .darwinConfigurations // {}] | map(keys | length) | add")
      echo "Generating GitLab CI for $total outputs..." >&2

      FLAKE_URL="git+file://$(${realpath} .)"

      # Get drv keys for all outputs (deps computed via nix-store below)
      ${nix} eval --json --impure --expr "import ${depsNix} { flakeUrl = \"$FLAKE_URL\"; system = \"$SYSTEM\"; }" > "$TMPDIR/drvkeys.json"

      # Compute transitive deps using nix-store -qR (instant SQLite lookup, no depth limit)
      echo "Computing dependencies..." >&2
      ${jq} -r '
        [(.packages // {}), (.checks // {}), (.devShells // {}), (.apps // {}),
         (.nixosConfigurations // {}), (.darwinConfigurations // {})
         | to_entries[].value.key]
        | unique | map(select(length > 0 and (startswith("template-") | not))) | .[]
      ' "$TMPDIR/drvkeys.json" > "$TMPDIR/keys.txt"
      : > "$TMPDIR/store_deps_parts.ndjson"
      while IFS= read -r key; do
        if ! ${nixStore} -qR "/nix/store/$key" > "$TMPDIR/deps_cur.txt" 2>&1; then
          echo "ERROR: nix-store -qR failed for /nix/store/$key" >&2
          cat "$TMPDIR/deps_cur.txt" >&2
          exit 1
        fi
        ${jq} -Rn --arg k "$key" \
          '[inputs | select(endswith(".drv")) | ltrimstr("/nix/store/")] | {($k): .}' \
          < "$TMPDIR/deps_cur.txt" >> "$TMPDIR/store_deps_parts.ndjson"
      done < "$TMPDIR/keys.txt"
      ${jq} -s 'add // {}' "$TMPDIR/store_deps_parts.ndjson" > "$TMPDIR/store_deps.json"

      # Inject nix-store deps into drvkeys.json so the jq pipeline can read them as .deps
      ${jq} --slurpfile sd "$TMPDIR/store_deps.json" '
        def inject_deps: with_entries(.value.deps = ($sd[0][.value.key] // []));
        .packages //= {} | .packages |= inject_deps |
        .checks //= {} | .checks |= inject_deps |
        .devShells //= {} | .devShells |= inject_deps |
        .apps //= {} | .apps |= inject_deps |
        .nixosConfigurations //= {} | .nixosConfigurations |= inject_deps |
        .darwinConfigurations //= {} | .darwinConfigurations |= inject_deps
      ' "$TMPDIR/drvkeys.json" > "$TMPDIR/drvkeys_full.json"
      mv "$TMPDIR/drvkeys_full.json" "$TMPDIR/drvkeys.json"

      # Do ALL the work in a single jq invocation:
      # 1. Build KEY_TO_JOB map with priority ordering
      # 2. Match deps for each job
      # 3. Output the final attrmap format
      ${jq} -c '
        # Build key->job map with priority ordering
        # Priority (lowest to highest): checks, devShells, apps, packages, nixosConfigurations, darwinConfigurations, templates
        # Within each: non-default first, then default
        def buildKeyToJob:
          ((.checks // {}) | to_entries | map(select(.key != "default")) | map({(.value.key): "checks:\(.key)"}) | add // {}) +
          ((.devShells // {}) | to_entries | map(select(.key != "default")) | map({(.value.key): "devShells:\(.key)"}) | add // {}) +
          ((.apps // {}) | to_entries | map(select(.key != "default")) | map({(.value.key): "apps:\(.key)"}) | add // {}) +
          ((.packages // {}) | to_entries | map(select(.key != "default")) | map({(.value.key): "packages:\(.key)"}) | add // {}) +
          ((.nixosConfigurations // {}) | to_entries | map({(.value.key): "nixosConfigurations:\(.key)"}) | add // {}) +
          ((.darwinConfigurations // {}) | to_entries | map({(.value.key): "darwinConfigurations:\(.key)"}) | add // {}) +
          ((.templates // {}) | to_entries | map(select(.key != "default")) | map({(.value.key): "templates:\(.key)"}) | add // {}) +
          (if (.checks // {}).default then {(.checks.default.key): "checks:default"} else {} end) +
          (if (.devShells // {}).default then {(.devShells.default.key): "devShells:default"} else {} end) +
          (if (.apps // {}).default then {(.apps.default.key): "apps:default"} else {} end) +
          (if (.packages // {}).default then {(.packages.default.key): "packages:default"} else {} end) +
          (if (.templates // {}).default then {(.templates.default.key): "templates:default"} else {} end);

        # Match deps for a job, filtering self-references
        def matchDeps($keyToJob; $selfName):
          [.[] | . as $dep | $keyToJob[$dep] // empty | select(. != $selfName)] | unique | sort;

        . as $data |
        buildKeyToJob as $keyToJob |

        # Build jobs array
        [
          ($data.packages // {} | to_entries[] |
            .key as $n | .value as $v |
            { name: "packages:\($n)", key: $v.key, needs: ($v.deps | matchDeps($keyToJob; "packages:\($n)")) }
          ),
          ($data.checks // {} | to_entries[] |
            .key as $n | .value as $v |
            { name: "checks:\($n)", key: $v.key, needs: ($v.deps | matchDeps($keyToJob; "checks:\($n)")) }
          ),
          ($data.devShells // {} | to_entries[] |
            .key as $n | .value as $v |
            { name: "devShells:\($n)", key: $v.key, needs: ($v.deps | matchDeps($keyToJob; "devShells:\($n)")) }
          ),
          ($data.apps // {} | to_entries[] |
            .key as $n | .value as $v |
            ($keyToJob[$v.key] // null) as $appIsPkg |
            {
              name: "apps:\($n)",
              key: $v.key,
              needs: (
                ($v.deps | matchDeps($keyToJob; "apps:\($n)")) +
                (if $appIsPkg and $appIsPkg != "apps:\($n)" then [$appIsPkg] else [] end)
              ) | unique | sort
            }
          ),
          ($data.nixosConfigurations // {} | to_entries[] |
            .key as $n | .value as $v |
            { name: "nixosConfigurations:\($n)", key: $v.key, needs: ($v.deps | matchDeps($keyToJob; "nixosConfigurations:\($n)")) }
          ),
          ($data.darwinConfigurations // {} | to_entries[] |
            .key as $n | .value as $v |
            { name: "darwinConfigurations:\($n)", key: $v.key, needs: ($v.deps | matchDeps($keyToJob; "darwinConfigurations:\($n)")) }
          ),
          ($data.templates // {} | to_entries[] |
            .key as $n | .value as $v |
            { name: "templates:\($n)", key: $v.key, needs: [] }
          )
        ] |

        # Convert to attrmap format
        {
          attrMap: (map({(.name): .key}) | add // {}),
          pkgDrvs: (map(select(.name | startswith("packages:") or startswith("checks:")) | {(.key): .name}) | add // {}),
          deps: (map({(.name): .needs}) | add // {})
        }
      ' "$TMPDIR/drvkeys.json" > "$TMPDIR/attrmap.json"

      # Generate the final config using nix eval (pure computation, no build)
      # gitlabConfig is passed directly (not as JSON) to support overlay functions
      CONFIG_JSON=$(${nix} eval --json --impure --expr "
        let
          pkgs = import ${pkgs.path} { system = \"$SYSTEM\"; };
          flake = builtins.getFlake \"$FLAKE_URL\";
          gen = import ${generatorNix};
        in gen {
          lib = pkgs.lib;
          system = \"$SYSTEM\";
          attrMapJson = builtins.readFile $TMPDIR/attrmap.json;
          gitlabConfig = flake.gitlab or null;
        }
      ")

      # Convert to YAML and output with header
      cat <<'HEADER'
  # =============================================================================
  # GitLab CI Configuration
  # Generated by: nix run .#gitlab-ci
  # DO NOT EDIT MANUALLY - regenerate with the command above
  # =============================================================================

  HEADER
      echo "$CONFIG_JSON" | ${pkgs.yq-go}/bin/yq -P
  '';
}