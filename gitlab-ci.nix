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
  depsNix = ./gitlab-ci-deps.nix;

in pkgs.writeShellScript "generate-gitlab-ci" ''
    set -euo pipefail

    SYSTEM=$(${nix} eval --raw --impure --expr 'builtins.currentSystem')
    OUTPUTS_JSON=$(${nix} flake show --json --allow-import-from-derivation 2>/dev/null)

    mapfile -t PACKAGES < <(echo "$OUTPUTS_JSON" | ${jq} -r ".packages.\"$SYSTEM\" // {} | keys[]")
    mapfile -t CHECKS < <(echo "$OUTPUTS_JSON" | ${jq} -r ".checks.\"$SYSTEM\" // {} | keys[]")
    mapfile -t DEVSHELLS < <(echo "$OUTPUTS_JSON" | ${jq} -r ".devShells.\"$SYSTEM\" // {} | keys[]")
    mapfile -t APPS < <(echo "$OUTPUTS_JSON" | ${jq} -r ".apps.\"$SYSTEM\" // {} | keys[]")

    total=$((''${#PACKAGES[@]} + ''${#CHECKS[@]} + ''${#DEVSHELLS[@]} + ''${#APPS[@]}))
    echo "Generating GitLab CI for $total outputs..." >&2

    TMPDIR=$(mktemp -d)
    trap 'rm -rf "$TMPDIR"' EXIT

    FLAKE_URL="git+file://$(pwd)"

    # Get all drv keys AND dependencies in one nix eval
    ${nix} eval --json --impure --expr "import ${depsNix} { flakeUrl = \"$FLAKE_URL\"; system = \"$SYSTEM\"; }" > "$TMPDIR/drvkeys.json"

    # Build lookup: drvkey -> jobname, drvname -> jobname
    # Initialize with dummy to avoid set -u issues with empty arrays
    declare -A KEY_TO_JOB=([_dummy_]=1)
    declare -A NAME_TO_JOB=([_dummy_]=1)

  # Build lookup tables. Order matters: later entries overwrite earlier for same drv.
  # Process checks first, then packages (so packages win when same drv).
  # Process 'default' last so it takes precedence over package aliases.

  for name in "''${CHECKS[@]}"; do
    key=$(${jq} -r ".checks.\"$name\".key // empty" "$TMPDIR/drvkeys.json")
    if [ -n "$key" ]; then
      KEY_TO_JOB["$key"]="checks:$name"
      drvname="''${key#*-}"
      NAME_TO_JOB["$drvname"]="checks:$name"
    fi
  done

  for name in "''${PACKAGES[@]}"; do
    [ "$name" = "default" ] && continue  # Skip default for now
    key=$(${jq} -r ".packages.\"$name\".key // empty" "$TMPDIR/drvkeys.json")
    if [ -n "$key" ]; then
      KEY_TO_JOB["$key"]="packages:$name"
      drvname="''${key#*-}"
      NAME_TO_JOB["$drvname"]="packages:$name"
    fi
  done

  # Now process 'default' so it overwrites aliases pointing to same drv
  if [[ " ''${PACKAGES[*]} " == *" default "* ]]; then
    key=$(${jq} -r ".packages.\"default\".key // empty" "$TMPDIR/drvkeys.json")
    if [ -n "$key" ]; then
      KEY_TO_JOB["$key"]="packages:default"
      drvname="''${key#*-}"
      NAME_TO_JOB["$drvname"]="packages:default"
    fi
  fi

    # Match deps (drv keys) against known jobs
    match_deps() {
      local selfname="$1"
      shift
      local deps_json="$1"
      
      # Parse deps array from JSON, match against known jobs
      local deps=()
      while IFS= read -r depkey; do
        [ -z "$depkey" ] && continue
        local job="''${KEY_TO_JOB[$depkey]:-}"
        if [ -z "$job" ]; then
          local depname="''${depkey#*-}"
          job="''${NAME_TO_JOB[$depname]:-}"
        fi
        if [ -n "$job" ] && [ "$job" != "$selfname" ]; then
          deps+=("$job")
        fi
      done < <(echo "$deps_json" | ${jq} -r '.[]')
      
      # Output as JSON array
      printf '%s\n' "''${deps[@]}" | ${jq} -R -s -c 'split("\n") | map(select(. != "")) | unique | sort'
    }

      # Remove dummies
      unset "KEY_TO_JOB[_dummy_]"
      unset "NAME_TO_JOB[_dummy_]"

    # Build jobs array
    echo "[" > "$TMPDIR/jobs.json"
    first=true

    for name in "''${PACKAGES[@]}"; do
      key=$(${jq} -r ".packages.\"$name\".key // empty" "$TMPDIR/drvkeys.json")
      deps_raw=$(${jq} -c ".packages.\"$name\".deps // []" "$TMPDIR/drvkeys.json")
      deps=$(match_deps "packages:$name" "$deps_raw")
      $first || echo "," >> "$TMPDIR/jobs.json"
      first=false
      echo "{\"name\":\"packages:$name\",\"key\":\"$key\",\"needs\":$deps}" >> "$TMPDIR/jobs.json"
    done

    for name in "''${CHECKS[@]}"; do
      key=$(${jq} -r ".checks.\"$name\".key // empty" "$TMPDIR/drvkeys.json")
      deps_raw=$(${jq} -c ".checks.\"$name\".deps // []" "$TMPDIR/drvkeys.json")
      deps=$(match_deps "checks:$name" "$deps_raw")
      $first || echo "," >> "$TMPDIR/jobs.json"
      first=false
      echo "{\"name\":\"checks:$name\",\"key\":\"$key\",\"needs\":$deps}" >> "$TMPDIR/jobs.json"
    done

    for name in "''${DEVSHELLS[@]}"; do
      key=$(${jq} -r ".devShells.\"$name\".key // empty" "$TMPDIR/drvkeys.json")
      deps_raw=$(${jq} -c ".devShells.\"$name\".deps // []" "$TMPDIR/drvkeys.json")
      deps=$(match_deps "devShells:$name" "$deps_raw")
      $first || echo "," >> "$TMPDIR/jobs.json"
      first=false
      echo "{\"name\":\"devShells:$name\",\"key\":\"$key\",\"needs\":$deps}" >> "$TMPDIR/jobs.json"
    done

    for name in "''${APPS[@]}"; do
      key=$(${jq} -r ".apps.\"$name\".key // empty" "$TMPDIR/drvkeys.json")
      app_is_pkg=""
      if [ -n "$key" ]; then
        # For apps, also check if the app itself is a package
        app_is_pkg="''${KEY_TO_JOB[$key]:-}"
        if [ -z "$app_is_pkg" ]; then
          appname="''${key#*-}"
          app_is_pkg="''${NAME_TO_JOB[$appname]:-}"
        fi
      fi
      deps_raw=$(${jq} -c ".apps.\"$name\".deps // []" "$TMPDIR/drvkeys.json")
      deps=$(match_deps "apps:$name" "$deps_raw")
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
