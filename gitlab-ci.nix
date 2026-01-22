# gitlab-ci.nix
#
# Returns a shell script that generates .gitlab-ci.yml.
# Uses nix flake show to discover outputs, then computes deps in parallel.
#
# Usage: nix run .#gitlab-ci > .gitlab-ci.yml
#
pkgs:

let
  nix = "${pkgs.nix}/bin/nix";
  jq = "${pkgs.jq}/bin/jq";
  generatorNix = ./gitlab-ci-generator.nix;
  attrMapperNix = ./gitlab-ci-attrmap.nix;

in pkgs.writeShellScript "generate-gitlab-ci" ''
    set -euo pipefail

    SYSTEM=$(${nix} eval --raw --impure --expr 'builtins.currentSystem')
    echo "Discovering flake outputs for $SYSTEM..." >&2

    # Fast: get output names via flake show
    OUTPUTS_JSON=$(${nix} flake show --json --allow-import-from-derivation 2>/dev/null)

    # Extract names for each category
    mapfile -t PACKAGES < <(echo "$OUTPUTS_JSON" | ${jq} -r ".packages.\"$SYSTEM\" // {} | keys[]")
    mapfile -t CHECKS < <(echo "$OUTPUTS_JSON" | ${jq} -r ".checks.\"$SYSTEM\" // {} | keys[]")
    mapfile -t DEVSHELLS < <(echo "$OUTPUTS_JSON" | ${jq} -r ".devShells.\"$SYSTEM\" // {} | keys[]")
    mapfile -t APPS < <(echo "$OUTPUTS_JSON" | ${jq} -r ".apps.\"$SYSTEM\" // {} | keys[]")

    total=$((''${#PACKAGES[@]} + ''${#CHECKS[@]} + ''${#DEVSHELLS[@]} + ''${#APPS[@]}))
    echo "Found: ''${#PACKAGES[@]} packages, ''${#CHECKS[@]} checks, ''${#DEVSHELLS[@]} devShells, ''${#APPS[@]} apps ($total total)" >&2

    TMPDIR=$(mktemp -d)
    trap 'rm -rf "$TMPDIR"' EXIT
    mkdir -p "$TMPDIR/jobs"

    FLAKE_URL="git+file://$(pwd)"

    echo "Computing attr map (parallel nix evals)..." >&2

    # Compute attrmap for a single output in parallel
    compute_job() {
      local category="$1" name="$2" outfile="$3"
      ${nix} eval --json --impure --expr "
        let
          pkgs = (builtins.getFlake \"nixpkgs\").legacyPackages.\"\$SYSTEM\";
          lib = pkgs.lib;
          flake = builtins.getFlake \"$FLAKE_URL\";
          
          drvKey = drv: lib.removePrefix \"/nix/store/\" (builtins.unsafeDiscardStringContext (toString drv.drvPath));
          drvName = key: let parts = lib.splitString \"-\" (lib.removeSuffix \".drv\" key); in lib.concatStringsSep \"-\" (lib.tail parts);
          
          safeReadDrv = path: let r = builtins.tryEval (builtins.readFile path); in if r.success then r.value else \"\";
          
          getDeps = drvPath:
            let
              content = safeReadDrv drvPath;
              parts = builtins.split '''\"/nix/store/([a-z0-9]+-[^\"]+\.drv)\"''' content;
            in lib.concatMap (x: if builtins.isList x && builtins.length x > 0 then [(builtins.head x)] else []) parts;
          
          drv = flake.$category.\"\$SYSTEM\".$name;
          key = drvKey drv;
          immediateDeps = getDeps drv.drvPath;
        in {
          name = \"$category:$name\";
          key = key;
          drvName = drvName key;
          deps = immediateDeps;
        }
      " > "$outfile" 2>/dev/null || echo '{"name":"'"$category:$name"'","key":"","drvName":"","deps":[]}' > "$outfile"
    }

    # Compute attrmap for an app
    compute_app() {
      local name="$1" outfile="$2"
      ${nix} eval --json --impure --expr "
        let
          pkgs = (builtins.getFlake \"nixpkgs\").legacyPackages.\"\$SYSTEM\";
          lib = pkgs.lib;
          flake = builtins.getFlake \"$FLAKE_URL\";
          
          drvName = key: let parts = lib.splitString \"-\" (lib.removeSuffix \".drv\" key); in lib.concatStringsSep \"-\" (lib.tail parts);
          safeReadDrv = path: let r = builtins.tryEval (builtins.readFile path); in if r.success then r.value else \"\";
          getDeps = drvPath:
            let
              content = safeReadDrv drvPath;
              parts = builtins.split '''\"/nix/store/([a-z0-9]+-[^\"]+\.drv)\"''' content;
            in lib.concatMap (x: if builtins.isList x && builtins.length x > 0 then [(builtins.head x)] else []) parts;
          
          app = flake.apps.\"\$SYSTEM\".$name;
          ctx = builtins.getContext app.program;
          ctxPath = lib.head (lib.attrNames ctx);
          key = lib.removePrefix \"/nix/store/\" ctxPath;
          deps = getDeps ctxPath;
        in {
          name = \"apps:$name\";
          key = key;
          drvName = drvName key;
          deps = deps;
        }
      " > "$outfile" 2>/dev/null || echo '{"name":"apps:'"$name"'","key":"","drvName":"","deps":[]}' > "$outfile"
    }

    # Launch all jobs in parallel
    pids=()
    
    for name in "''${PACKAGES[@]}"; do
      compute_job packages "$name" "$TMPDIR/jobs/pkg_$name.json" &
      pids+=($!)
    done
    
    for name in "''${CHECKS[@]}"; do
      compute_job checks "$name" "$TMPDIR/jobs/chk_$name.json" &
      pids+=($!)
    done
    
    for name in "''${DEVSHELLS[@]}"; do
      compute_job devShells "$name" "$TMPDIR/jobs/dev_$name.json" &
      pids+=($!)
    done
    
    for name in "''${APPS[@]}"; do
      compute_app "$name" "$TMPDIR/jobs/app_$name.json" &
      pids+=($!)
    done

    # Wait with progress
    total=''${#pids[@]}
    done_count=0
    for pid in "''${pids[@]}"; do
      wait "$pid" 2>/dev/null || true
      ((done_count++))
      printf '\r  Progress: %d/%d' "$done_count" "$total" >&2
    done
    echo "" >&2

    echo "Resolving dependencies..." >&2

    # Combine results and resolve deps to job names
    ${jq} -s '
      # Build lookup tables
      (map(select(.key != "") | {(.key): .name}) | add // {}) as $keyToJob |
      (map(select(.drvName != "") | {(.drvName): .name}) | add // {}) as $nameToJob |
      
      # For each job, resolve deps to job names
      map(. + {
        needs: (
          [.deps[] | 
            (. as $d | $keyToJob[$d] // $nameToJob[($d | split("-") | .[1:] | join("-") | rtrimstr(".drv"))]) // null
          ] | map(select(. != null and . != .name)) | unique | sort
        )
      }) |
      
      # Build final structure
      {
        attrMap: (map({(.name): .key}) | add // {}),
        pkgDrvs: (map(select(.name | startswith("packages:") or startswith("checks:")) | {(.key): .name}) | add // {}),
        deps: (map({(.name): .needs}) | add // {})
      }
    ' "$TMPDIR/jobs"/*.json > "$TMPDIR/attrmap.json"

    echo "Generating gitlab-ci.yml..." >&2

    # Get gitlab config
    GITLAB_CONFIG=$(${nix} eval --json "$FLAKE_URL#gitlab" 2>/dev/null || echo '{}')

    ATTRMAP_JSON=$(cat "$TMPDIR/attrmap.json")
    
    # Build final yaml
    RESULT=$(${nix} build --no-link --print-out-paths --impure --expr "
      let
        pkgs = import ${pkgs.path} { system = \"$SYSTEM\"; };
        gen = import ${generatorNix};
        config = gen {
          lib = pkgs.lib;
          system = \"$SYSTEM\";
          attrMapJson = '''$ATTRMAP_JSON''';
          gitlabConfigJson = '''$GITLAB_CONFIG''';
        };
      in pkgs.runCommand \"gitlab-ci.yml\" {
        nativeBuildInputs = [ pkgs.yq-go ];
        passAsFile = [ \"configJson\" ];
        configJson = builtins.toJSON config;
      } '''
        \''${pkgs.yq-go}/bin/yq -P < \"\$configJsonPath\" > config.yml
        {
          cat <<'HEADER'
  # =============================================================================
  # GitLab CI Configuration
  # Generated by: nix run .#gitlab-ci
  # DO NOT EDIT MANUALLY - regenerate with the command above
  # =============================================================================

  HEADER
          cat config.yml
        } > \$out
      '''
    ")

    cat "$RESULT"
''
