# gitlab-ci.nix
#
# Returns a shell script that generates .gitlab-ci.yml.
# Uses nix flake show to discover outputs, computes deps via drv file reading.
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

      OUTPUTS_JSON=$(${nix} flake show --json --allow-import-from-derivation 2>/dev/null)

      mapfile -t PACKAGES < <(echo "$OUTPUTS_JSON" | ${jq} -r ".packages.\"$SYSTEM\" // {} | keys[]")
      mapfile -t CHECKS < <(echo "$OUTPUTS_JSON" | ${jq} -r ".checks.\"$SYSTEM\" // {} | keys[]")
      mapfile -t DEVSHELLS < <(echo "$OUTPUTS_JSON" | ${jq} -r ".devShells.\"$SYSTEM\" // {} | keys[]")
      mapfile -t APPS < <(echo "$OUTPUTS_JSON" | ${jq} -r ".apps.\"$SYSTEM\" // {} | keys[]")

      echo "Found: ''${#PACKAGES[@]} packages, ''${#CHECKS[@]} checks, ''${#DEVSHELLS[@]} devShells, ''${#APPS[@]} apps" >&2

      TMPDIR=$(mktemp -d)
      trap 'rm -rf "$TMPDIR"' EXIT

      FLAKE_URL="git+file://$(pwd)"

      echo "Getting drv paths..." >&2

      # Get all drv keys in one nix eval (fast)
      cat > "$TMPDIR/getdrvs.nix" << NIXEOF
  let
    lib = (builtins.getFlake "nixpkgs").lib;
    flake = builtins.getFlake "$FLAKE_URL";
    drvKey = drv: lib.removePrefix "/nix/store/" (builtins.unsafeDiscardStringContext (toString drv.drvPath));
    appKey = app: let ctx = builtins.getContext app.program; in lib.removePrefix "/nix/store/" (lib.head (lib.attrNames ctx));
    
    packages = lib.mapAttrs (n: drv: drvKey drv) (flake.packages."$SYSTEM" or {});
    checks = lib.mapAttrs (n: drv: drvKey drv) (flake.checks."$SYSTEM" or {});
    devShells = lib.mapAttrs (n: drv: drvKey drv) (flake.devShells."$SYSTEM" or {});
    apps = lib.mapAttrs (n: app: appKey app) (flake.apps."$SYSTEM" or {});
  in { inherit packages checks devShells apps; }
  NIXEOF
      ${nix} eval --json --impure --file "$TMPDIR/getdrvs.nix" > "$TMPDIR/drvkeys.json"

      echo "Reading drv files for deps (parallel)..." >&2

      # Build lookup: drvkey -> jobname, drvname -> jobname
      # Initialize with dummy to avoid set -u issues with empty arrays
      declare -A KEY_TO_JOB=([_dummy_]=1)
      declare -A NAME_TO_JOB=([_dummy_]=1)

      echo "Populating lookup tables from ''${#PACKAGES[@]} packages and ''${#CHECKS[@]} checks..." >&2
      for name in "''${PACKAGES[@]}"; do
        key=$(${jq} -r ".packages.\"$name\" // empty" "$TMPDIR/drvkeys.json")
        echo "  packages:$name -> $key" >&2
        if [ -n "$key" ]; then
          KEY_TO_JOB["$key"]="packages:$name"
          drvname="''${key#*-}"
          NAME_TO_JOB["$drvname"]="packages:$name"
        fi
      done

      for name in "''${CHECKS[@]}"; do
        key=$(${jq} -r ".checks.\"$name\" // empty" "$TMPDIR/drvkeys.json")
        if [ -n "$key" ]; then
          KEY_TO_JOB["$key"]="checks:$name"
          drvname="''${key#*-}"
          NAME_TO_JOB["$drvname"]="checks:$name"
        fi
      done

      # Recursive function to collect all transitive drv deps up to max depth
      # Uses memoization via SEEN_DRVS to avoid re-reading the same drv
      declare -A SEEN_DRVS=([_dummy_]=1)
      MAX_DEPTH=5
      
      get_all_deps() {
        local drvkey="$1" depth="$2"
        
        # Base cases - use explicit return 0 to avoid set -e issues
        [ -z "$drvkey" ] && return 0
        [ "$depth" -gt "$MAX_DEPTH" ] && return 0
        [[ "$drvkey" =~ ^[a-z0-9]{32}- ]] || return 0
        [ -n "''${SEEN_DRVS[$drvkey]:-}" ] && return 0
        
        SEEN_DRVS["$drvkey"]=1
        
        local drvpath="/nix/store/$drvkey"
        [ ! -f "$drvpath" ] && return 0
        
        # Get direct deps
        local subdeps
        subdeps=$(grep -oE '[a-z0-9]{32}-[^"]+\.drv' "$drvpath" 2>/dev/null | sort -u) || true
        
        local depkey
        for depkey in $subdeps; do
          [ -z "$depkey" ] && continue
          # Recurse into deps
          get_all_deps "$depkey" $((depth + 1)) || true
        done
        return 0
      }
      
      # Function to get deps from a drv key (reads drv files recursively, matches against known jobs)
      get_deps() {
        local drvkey="$1" selfname="$2"
        
        if [ -z "$drvkey" ]; then
          echo "[]"
          return
        fi
        
        # Reset memoization for this job (keep dummy for set -u)
        SEEN_DRVS=([_dummy_]=1)
        
        # Collect all transitive deps
        get_all_deps "$drvkey" 0
        
        echo "  $selfname: collected ''${#SEEN_DRVS[@]} drvs" >&2
        
        # Match collected deps against known jobs
        local deps=()
        local matched=0
        for depkey in "''${!SEEN_DRVS[@]}"; do
          [ "$depkey" = "$drvkey" ] && continue  # Skip self
          [ "$depkey" = "_dummy_" ] && continue  # Skip dummy
          local job="''${KEY_TO_JOB[$depkey]:-}"
          if [ -z "$job" ]; then
            local depname="''${depkey#*-}"
            job="''${NAME_TO_JOB[$depname]:-}"
          fi
          if [ -n "$job" ] && [ "$job" != "$selfname" ]; then
            deps+=("$job")
            matched=$((matched + 1))
          fi
        done
        echo "    -> matched $matched jobs: ''${deps[*]:-none}" >&2
        
        # Output as JSON array
        printf '%s\n' "''${deps[@]}" | ${jq} -R -s -c 'split("\n") | map(select(. != "")) | unique | sort'
      }

      # Remove dummies before counting
      unset "KEY_TO_JOB[_dummy_]"
      unset "NAME_TO_JOB[_dummy_]"
      
      echo "Building job list..." >&2
      echo "KEY_TO_JOB has ''${#KEY_TO_JOB[@]} entries" >&2
      echo "NAME_TO_JOB has ''${#NAME_TO_JOB[@]} entries" >&2

      # Build jobs array
      echo "[" > "$TMPDIR/jobs.json"
      first=true

      for name in "''${PACKAGES[@]}"; do
        key=$(${jq} -r ".packages.\"$name\" // empty" "$TMPDIR/drvkeys.json")
        deps=$(get_deps "$key" "packages:$name")
        $first || echo "," >> "$TMPDIR/jobs.json"
        first=false
        echo "{\"name\":\"packages:$name\",\"key\":\"$key\",\"needs\":$deps}" >> "$TMPDIR/jobs.json"
      done

      for name in "''${CHECKS[@]}"; do
        key=$(${jq} -r ".checks.\"$name\" // empty" "$TMPDIR/drvkeys.json")
        deps=$(get_deps "$key" "checks:$name")
        echo "    deps JSON: $deps" >&2
        $first || echo "," >> "$TMPDIR/jobs.json"
        first=false
        echo "{\"name\":\"checks:$name\",\"key\":\"$key\",\"needs\":$deps}" >> "$TMPDIR/jobs.json"
      done

      for name in "''${DEVSHELLS[@]}"; do
        key=$(${jq} -r ".devShells.\"$name\" // empty" "$TMPDIR/drvkeys.json")
        deps=$(get_deps "$key" "devShells:$name")
        $first || echo "," >> "$TMPDIR/jobs.json"
        first=false
        echo "{\"name\":\"devShells:$name\",\"key\":\"$key\",\"needs\":$deps}" >> "$TMPDIR/jobs.json"
      done

      for name in "''${APPS[@]}"; do
        key=$(${jq} -r ".apps.\"$name\" // empty" "$TMPDIR/drvkeys.json")
        app_is_pkg=""
        if [ -n "$key" ]; then
          # For apps, also check if the app itself is a package
          app_is_pkg="''${KEY_TO_JOB[$key]:-}"
          if [ -z "$app_is_pkg" ]; then
            appname="''${key#*-}"
            app_is_pkg="''${NAME_TO_JOB[$appname]:-}"
          fi
        fi
        deps=$(get_deps "$key" "apps:$name")
        # Add the app's own package if it matches
        if [ -n "$app_is_pkg" ]; then
          deps=$(echo "$deps" | ${jq} -c ". + [\"$app_is_pkg\"] | unique | sort")
        fi
        $first || echo "," >> "$TMPDIR/jobs.json"
        first=false
        echo "{\"name\":\"apps:$name\",\"key\":\"$key\",\"needs\":$deps}" >> "$TMPDIR/jobs.json"
      done

      echo "]" >> "$TMPDIR/jobs.json"

      # Convert to attrmap format
      ${jq} '
        {
          attrMap: (map({(.name): .key}) | add // {}),
          pkgDrvs: (map(select(.name | startswith("packages:") or startswith("checks:")) | {(.key): .name}) | add // {}),
          deps: (map({(.name): .needs}) | add // {})
        }
      ' "$TMPDIR/jobs.json" > "$TMPDIR/attrmap.json"

      echo "Generating gitlab-ci.yml..." >&2

      GITLAB_CONFIG=$(${nix} eval --json "$FLAKE_URL#gitlab" 2>/dev/null || echo '{}')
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
