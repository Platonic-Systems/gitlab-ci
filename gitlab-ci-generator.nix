# gitlab-ci-generator.nix
#
# Pure Nix function that generates GitLab CI config as an attribute set.
# The result is serialized to JSON, then converted to YAML by the caller.
#
{ lib, system, attrMapJson, gitlabConfigJson ? "{}" }:

let
  # attrMapJson contains: { attrMap, pkgDrvs, deps }
  attrMapData = builtins.fromJSON attrMapJson;

  # attrMap: { "packages:foo": "<drv-key>", ... }
  attrMap = attrMapData.attrMap or attrMapData;

  # pkgDrvs: { "<drv-key>": "packages:foo", ... } - reverse map for packages only
  pkgDrvs = attrMapData.pkgDrvs or { };

  # deps: { "packages:foo": ["<drv-key>", ...], ... } - dependencies per job
  jobDeps = attrMapData.deps or { };

  # Find which packages a job depends on
  findNeeds = jobName:
    let
      deps = jobDeps.${jobName} or [ ];
      # Filter to only deps that are flake packages
      pkgDeps = lib.filter (d:
        let stripped = lib.removePrefix "/nix/store/" d;
        in pkgDrvs ? ${stripped}) deps;
      # Map to job names
      needs = map (d: pkgDrvs.${lib.removePrefix "/nix/store/" d}) pkgDeps;
    in lib.sort lib.lessThan (lib.unique needs);

  # Parse job name to get category/name
  parseJobName = jobName:
    let parts = lib.splitString ":" jobName;
    in {
      category = builtins.elemAt parts 0;
      name = builtins.elemAt parts 1;
    };

  # Generate a single job as an attrset
  mkJob = jobName:
    let
      parsed = parseJobName jobName;
      stage = if parsed.category == "checks" then
        "test"
      else if parsed.category == "apps" then
        "validate"
      else
        "build";
      attr = ".#${parsed.category}.${system}.${parsed.name}";
      drvKey = attrMap.${jobName};
      needs = findNeeds jobName;
      # Apps need special handling: some have buildable .program derivations,
      # others have string paths with context pointing to another derivation.
      # Try direct build first, fall back to extracting drv from string context.
      script = if parsed.category == "apps" then
        [
          ''
            nix build ${attr}.program --no-link --print-build-logs 2>/dev/null || nix build --no-link --print-build-logs "$(nix eval --raw --impure --expr 'builtins.head (builtins.attrNames (builtins.getContext (builtins.getFlake (toString ./.)).${parsed.category}.${system}.${parsed.name}.program))')"''
        ]
      else
        [ "nix build ${attr} --no-link --print-build-logs" ];
      baseJob = { inherit stage script; };
    in {
      name = jobName;
      value = baseJob // { inherit needs; };
    };

  # All jobs as an attrset
  jobs = lib.listToAttrs (map mkJob (builtins.attrNames attrMap));

  # Custom gitlab config from flake's `gitlab` output
  gitlabConfig = builtins.fromJSON gitlabConfigJson;

  # Default config
  defaultConfig = {
    stages = [ "build" "test" "validate" ];
    variables = { NIX_CONFIG = "experimental-features = nix-command flakes"; };
    "flake:show" = {
      stage = "build";
      script = [ "nix flake show --allow-import-from-derivation" ];
      needs = [ ];
    };
    "flake:check" = {
      stage = "validate";
      script = [ "nix flake check --print-build-logs" ];
      needs = [ ];
    };
    "gitlab-ci:check" = {
      stage = "validate";
      script = [
        "nix run .#gitlab-ci > .gitlab-ci.yml.new"
        "diff -u .gitlab-ci.yml .gitlab-ci.yml.new || (echo 'ERROR: .gitlab-ci.yml is out of date. Run: nix run .#gitlab-ci > .gitlab-ci.yml' && exit 1)"
      ];
      needs = [ ];
    };
  };

  # Merge order: defaults, then jobs, then custom gitlab config (custom wins)
in defaultConfig // jobs // gitlabConfig
