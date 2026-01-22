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

    echo "Found: ''${#PACKAGES[@]} packages, ''${#CHECKS[@]} checks, ''${#DEVSHELLS[@]} devShells, ''${#APPS[@]} apps" >&2

    TMPDIR=$(mktemp -d)
    trap 'rm -rf "$TMPDIR"' EXIT
    mkdir -p "$TMPDIR/jobs"

    FLAKE_URL="git+file://$(pwd)"

    # Get drv key for a flake output
    get_drv_key() {
      local category="$1" name="$2"
      ${nix} eval --raw --impure --expr "
        let
          flake = builtins.getFlake \"$FLAKE_URL\";
          drv = flake.$category.\"\$SYSTEM\".$name;
        in builtins.substring 11 999 (builtins.unsafeDiscardStringContext (toString drv.drvPath))
      " 2>/dev/null || echo ""
    }

    # Get drv key for an app (from program context)
    get_app_drv_key() {
      local name="$1"
      ${nix} eval --raw --impure --expr "
        let
          lib = (builtins.getFlake \"nixpkgs\").lib;
          flake = builtins.getFlake \"$FLAKE_URL\";
          app = flake.apps.\"\$SYSTEM\".$name;
          ctx = builtins.getContext app.program;
          path = lib.head (lib.attrNames ctx);
        in lib.removePrefix \"/nix/store/\" path
      " 2>/dev/null || echo ""
    }

    # Build package drv key lookup table
    echo "Building package lookup table..." >&2
    declare -A PKG_DRV_TO_JOB
    declare -A PKG_NAME_TO_JOB
    for name in "''${PACKAGES[@]}"; do
      key=$(get_drv_key packages "$name")
      if [ -n "$key" ]; then
        PKG_DRV_TO_JOB["$key"]="packages:$name"
        # Also store by name (part after hash)
        drvname="''${key#*-}"
        PKG_NAME_TO_JOB["$drvname"]="packages:$name"
      fi
    done &
    
    # Also add checks to lookup
    for name in "''${CHECKS[@]}"; do
      key=$(get_drv_key checks "$name")
      if [ -n "$key" ]; then
        PKG_DRV_TO_JOB["$key"]="checks:$name"
        drvname="''${key#*-}"
        PKG_NAME_TO_JOB["$drvname"]="checks:$name"
      fi
    done &
    wait

    echo "Collecting dependencies in parallel..." >&2

    # Process a single job - get its deps by reading drv file
    process_job() {
      local jobname="$1" drvkey="$2" outfile="$3"
      
      if [ -z "$drvkey" ]; then
        echo "{\"name\":\"$jobname\",\"key\":\"\",\"needs\":[]}" > "$outfile"
        return
      fi

      # Read drv file and find deps that match our packages/checks
      local drvpath="/nix/store/$drvkey"
      local needs=()
      
      if [ -f "$drvpath" ]; then
        # Extract all .drv paths from the drv file
        local deps
        deps=$(grep -oE '/nix/store/[a-z0-9]+-[^"]+\.drv' "$drvpath" 2>/dev/null | sort -u || true)
        
        for dep in $deps; do
          local depkey="''${dep#/nix/store/}"
          local depname="''${depkey#*-}"
          
          # Check exact match first
          if [ -n "''${PKG_DRV_TO_JOB[$depkey]:-}" ]; then
            needs+=("''${PKG_DRV_TO_JOB[$depkey]}")
          # Then check name match
          elif [ -n "''${PKG_NAME_TO_JOB[$depname]:-}" ]; then
            needs+=("''${PKG_NAME_TO_JOB[$depname]}")
          fi
        done
      fi
      
      # Remove self from needs
      local self_removed=()
      for n in "''${needs[@]}"; do
        [ "$n" != "$jobname" ] && self_removed+=("$n")
      done
      
      # Unique and sort
      local unique_needs
      unique_needs=$(printf '%s\n' "''${self_removed[@]}" | sort -u | ${jq} -R -s -c 'split("\n") | map(select(. != ""))')
      
      echo "{\"name\":\"$jobname\",\"key\":\"$drvkey\",\"needs\":$unique_needs}" > "$outfile"
    }

    # Process all packages in parallel
    pids=()
    for name in "''${PACKAGES[@]}"; do
      key=$(get_drv_key packages "$name")
      process_job "packages:$name" "$key" "$TMPDIR/jobs/packages_$name.json" &
      pids+=($!)
    done

    # Process all checks in parallel
    for name in "''${CHECKS[@]}"; do
      key=$(get_drv_key checks "$name")
      process_job "checks:$name" "$key" "$TMPDIR/jobs/checks_$name.json" &
      pids+=($!)
    done

    # Process all devShells in parallel
    for name in "''${DEVSHELLS[@]}"; do
      key=$(get_drv_key devShells "$name")
      process_job "devShells:$name" "$key" "$TMPDIR/jobs/devShells_$name.json" &
      pids+=($!)
    done

    # Process all apps in parallel
    for name in "''${APPS[@]}"; do
      key=$(get_app_drv_key "$name")
      process_job "apps:$name" "$key" "$TMPDIR/jobs/apps_$name.json" &
      pids+=($!)
    done

    # Wait for all jobs
    for pid in "''${pids[@]}"; do
      wait "$pid" 2>/dev/null || true
    done

    echo "Generating gitlab-ci.yml..." >&2

    # Combine all job results into attrmap format
    ${jq} -s '
      {
        attrMap: (map({(.name): .key}) | add // {}),
        pkgDrvs: (map(select(.name | startswith("packages:") or startswith("checks:")) | {(.key): .name}) | add // {}),
        deps: (map({(.name): .needs}) | add // {})
      }
    ' "$TMPDIR/jobs"/*.json > "$TMPDIR/attrmap.json"

    # Get gitlab config
    GITLAB_CONFIG=$(${nix} eval --json "$FLAKE_URL#gitlab" 2>/dev/null || echo '{}')

  # Build final yaml
  ATTRMAP_JSON=$(cat "$TMPDIR/attrmap.json")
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
