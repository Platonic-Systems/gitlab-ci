# gitlab-ci.nix
#
# Returns a shell script that generates .gitlab-ci.yml.
# The script discovers the current flake's outputs at runtime,
# then builds a derivation to generate the YAML (for caching).
#
# Usage: nix run .#gitlab-ci > .gitlab-ci.yml
#
pkgs:

let
  nix = "${pkgs.nix}/bin/nix";
  jq = "${pkgs.jq}/bin/jq";

  generatorNix = ./gitlab-ci-generator.nix;

  # Categories that are direct derivations
  categories = [ "packages" "checks" "devShells" ];

  # Shell function to extract names as array
  extractToArray = ''
    extract_names() {
      local category="$1"
      local -n arr="$2"
      local name
      while IFS= read -r name; do
        [ -n "$name" ] && arr+=("$name")
      done < <(echo "$OUTPUTS_JSON" | ${jq} -r ".$category.\"$SYSTEM\" // {} | keys[]")
    }
  '';

  # Shell function to add entries for a category (parallelized)
  addEntries = ''
    add_entries() {
      local category="$1"
      shift
      local names=("$@")
      local n=''${#names[@]}
      [ "$n" -eq 0 ] && return

      echo "Processing $n $category entries in parallel..." >&2
      mkdir -p "$TMPDIR/$category"

      # Launch parallel jobs
      local pids=()
      for name in "''${names[@]}"; do
        (
          local attr=".#$category.$SYSTEM.$name"
          local drv_file="$TMPDIR/$category/$name.json"
          local key_file="$TMPDIR/$category/$name.key"
          echo "showing drv for $attr..." >&2
          ${nix} derivation show "$attr" > "$drv_file" 2>/dev/null || exit 0
          local key
          key=$(${jq} -r '(if .derivations then .derivations else . end) | keys[0] | gsub("/nix/store/"; "") // empty' < "$drv_file" 2>/dev/null || true)
          echo "got $key for $attr" >&2
          [ -n "$key" ] && echo "$key" > "$key_file"
        ) &
        pids+=($!)
      done

      # Wait for all jobs
      for pid in "''${pids[@]}"; do
        wait "$pid" 2>/dev/null || true
      done

      # Collect results in order
      for name in "''${names[@]}"; do
        local key_file="$TMPDIR/$category/$name.key"
        if [ -f "$key_file" ]; then
          local key
          key=$(cat "$key_file")
          [ "$FIRST" = true ] && FIRST=false || printf ","
          printf '  "%s:%s": "%s"' "$category" "$name" "$key"
        fi
      done
    }

    # Add app entries - extract derivation from string context (parallelized)
    add_app_entries() {
      local names=("$@")
      local n=''${#names[@]}
      [ "$n" -eq 0 ] && return

      echo "Processing $n apps in parallel..." >&2
      mkdir -p "$TMPDIR/apps"

      # Launch parallel jobs
      local pids=()
      for name in "''${names[@]}"; do
        (
          local attr=".#apps.$SYSTEM.$name"
          echo "showing drv for $attr..." >&2
          local drv_file="$TMPDIR/apps/$name.json"
          local key_file="$TMPDIR/apps/$name.key"

          # Try direct derivation show first, fall back to extracting from string context
          if ${nix} derivation show "$attr.program" > "$drv_file" 2>/dev/null; then
            : # success
          else
            # Extract derivation path from string context
            local drv
            drv=$(${nix} eval --raw --impure --expr "builtins.head (builtins.attrNames (builtins.getContext (builtins.getFlake (toString ./.)).apps.$SYSTEM.$name.program))" 2>/dev/null) || exit 0
            ${nix} derivation show "$drv" > "$drv_file" 2>/dev/null || exit 0
          fi

          local key
          key=$(${jq} -r '(if .derivations then .derivations else . end) | keys[0] | gsub("/nix/store/"; "") // empty' < "$drv_file" 2>/dev/null || true)
          echo "got $key for $attr" >&2
          [ -n "$key" ] && echo "$key" > "$key_file"
        ) &
        pids+=($!)
      done

      # Wait for all jobs
      for pid in "''${pids[@]}"; do
        wait "$pid" 2>/dev/null || true
      done

      # Collect results and merge derivations
      for name in "''${names[@]}"; do
        local key_file="$TMPDIR/apps/$name.key"
        local drv_file="$TMPDIR/apps/$name.json"
        if [ -f "$key_file" ]; then
          local key
          key=$(cat "$key_file")
          [ "$FIRST" = true ] && FIRST=false || printf ","
          printf '  "apps:%s": "%s"' "$name" "$key"
          # Merge app derivation info into main derivations file
          if [ -f "$drv_file" ]; then
            ${jq} -s '.[0] * .[1]' "$TMPDIR/derivations.json" "$drv_file" > "$TMPDIR/derivations.tmp" && mv "$TMPDIR/derivations.tmp" "$TMPDIR/derivations.json"
          fi
        fi
      done
    }
  '';

in pkgs.writeShellScript "generate-gitlab-ci" ''
    set -euo pipefail

    SYSTEM=$(${nix} eval --raw --impure --expr 'builtins.currentSystem')
    echo "Querying flake outputs for $SYSTEM..." >&2

    OUTPUTS_JSON=$(${nix} flake show --json --allow-import-from-derivation 2>/dev/null)

    ${extractToArray}
    ${addEntries}

    # Extract names for each category into arrays
    ${
      pkgs.lib.concatMapStringsSep "\n  " (cat: ''
        ${pkgs.lib.toUpper cat}=()
        extract_names ${cat} ${pkgs.lib.toUpper cat}'') categories
    }
    APPS=()
    extract_names apps APPS

    # Build list of all attrs for batch derivation query (apps excluded - handled separately)
    ATTRS=()
    ${
      pkgs.lib.concatMapStringsSep "\n  " (cat:
        ''
          for name in "''${${
            pkgs.lib.toUpper cat
          }[@]}"; do ATTRS+=(".#${cat}.$SYSTEM.$name"); done'') categories
    }

    echo "Querying derivation info for ''${#ATTRS[@]} outputs..." >&2

    TMPDIR=$(mktemp -d)
    trap 'rm -rf "$TMPDIR"' EXIT

    if [ "''${#ATTRS[@]}" -gt 0 ]; then
      ${nix} derivation show "''${ATTRS[@]}" 2>/dev/null > "$TMPDIR/derivations.json"
    else
      echo '{"derivations":{}}' > "$TMPDIR/derivations.json"
    fi

    echo "Building attr -> derivation mapping..." >&2
    {
      echo "{"
      FIRST=true
      ${
        pkgs.lib.concatMapStringsSep "\n    "
        (cat: ''add_entries ${cat} "''${${pkgs.lib.toUpper cat}[@]}"'')
        categories
      }
      # Add apps with derivation keys extracted from string context
      add_app_entries "''${APPS[@]}"
      echo ""
      echo "}"
    } > "$TMPDIR/attrmap.json"

    # Extract custom gitlab config from flake (if present)
    GITLAB_CONFIG=$(${nix} eval --json .#gitlab 2>/dev/null || echo '{}')
    echo "$GITLAB_CONFIG" > "$TMPDIR/gitlab.json"

    echo "Generating .gitlab-ci.yml..." >&2

    # Build a derivation that generates the YAML from the collected data
    # This caches the result so repeated runs don't rebuild
    RESULT=$(${nix} build --no-link --print-out-paths --impure --expr "
      let
        pkgs = import ${pkgs.path} { system = \"$SYSTEM\"; };
        gen = import ${generatorNix};
        config = gen {
          lib = pkgs.lib;
          system = \"$SYSTEM\";
          attrMapJson = builtins.readFile $TMPDIR/attrmap.json;
          derivationsJson = builtins.readFile $TMPDIR/derivations.json;
          gitlabConfigJson = builtins.readFile $TMPDIR/gitlab.json;
        };
        configJson = builtins.toJSON config;
      in pkgs.runCommand \"gitlab-ci.yml\" {
        nativeBuildInputs = [ pkgs.yq-go ];
        passAsFile = [ \"configJson\" ];
        inherit configJson;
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
