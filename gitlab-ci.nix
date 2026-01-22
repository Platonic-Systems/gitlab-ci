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
    ${nix} eval --json --impure --expr "
      let
        lib = (builtins.getFlake \"nixpkgs\").lib;
        flake = builtins.getFlake \"$FLAKE_URL\";
        drvKey = drv: lib.removePrefix \"/nix/store/\" (builtins.unsafeDiscardStringContext (toString drv.drvPath));
        appKey = app: let ctx = builtins.getContext app.program; in lib.removePrefix \"/nix/store/\" (lib.head (lib.attrNames ctx));
        
        packages = lib.mapAttrs (n: drv: drvKey drv) (flake.packages.\"\$SYSTEM\" or {});
        checks = lib.mapAttrs (n: drv: drvKey drv) (flake.checks.\"\$SYSTEM\" or {});
        devShells = lib.mapAttrs (n: drv: drvKey drv) (flake.devShells.\"\$SYSTEM\" or {});
        apps = lib.mapAttrs (n: app: appKey app) (flake.apps.\"\$SYSTEM\" or {});
      in { inherit packages checks devShells apps; }
    " > "$TMPDIR/drvkeys.json"

    echo "Reading drv files for deps (parallel)..." >&2

    # Build lookup: drvkey -> jobname, drvname -> jobname
    declare -A KEY_TO_JOB
    declare -A NAME_TO_JOB

    for name in "''${PACKAGES[@]}"; do
      key=$(${jq} -r ".packages.\"$name\" // empty" "$TMPDIR/drvkeys.json")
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

    # Function to get deps from a drv key (reads drv file, matches against known jobs)
    get_deps() {
      local drvkey="$1" selfname="$2"
      
      if [ -z "$drvkey" ]; then
        echo "[]"
        return
      fi
      
      local drvpath="/nix/store/$drvkey"
      
      if [ ! -f "$drvpath" ]; then
        echo "[]"
        return
      fi
      
      # Extract all drv paths, match against known jobs
      local deps=()
      while IFS= read -r depkey; do
        [ -z "$depkey" ] && continue
        # Validate depkey looks like a drv key before using as array subscript
        [[ "$depkey" =~ ^[a-z0-9]{32}- ]] || continue
        local job="''${KEY_TO_JOB[$depkey]:-}"
        if [ -z "$job" ]; then
          local depname="''${depkey#*-}"
          job="''${NAME_TO_JOB[$depname]:-}"
        fi
        if [ -n "$job" ] && [ "$job" != "$selfname" ]; then
          deps+=("$job")
        fi
      done < <(grep -oE '[a-z0-9]{32}-[^"]+\.drv' "$drvpath" 2>/dev/null | sort -u)
      
      # Output as JSON array
      printf '%s\n' "''${deps[@]}" | ${jq} -R -s -c 'split("\n") | map(select(. != "")) | unique | sort'
    }

    echo "Building job list..." >&2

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
