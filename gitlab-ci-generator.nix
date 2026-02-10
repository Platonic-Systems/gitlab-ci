# gitlab-ci-generator.nix
#
# Pure Nix function that generates GitLab CI config as an attribute set.
# The result is serialized to JSON, then converted to YAML by the caller.
#
# gitlabConfig customization:
#   - null: use defaults only
#   - function: receives generated config, returns final config
#   - attrset: merged on top of generated config
#
{ lib, system, attrMapJson, gitlabConfig ? null }:

let
  # attrMapJson contains: { attrMap, pkgDrvs, deps }
  attrMapData = builtins.fromJSON attrMapJson;

  # attrMap: { "packages:foo": "<drv-key>", ... }
  attrMap = attrMapData.attrMap or attrMapData;

  # pkgDrvs: { "<drv-key>": "packages:foo", ... } - reverse map for packages only
  pkgDrvs = attrMapData.pkgDrvs or { };

  # deps: { "packages:foo": ["packages:bar", "checks:baz"], ... } - job dependencies
  jobDeps = attrMapData.deps or { };

  # Get job dependencies (already resolved to job names by shell script)
  findNeeds = jobName:
    let deps = jobDeps.${jobName} or [ ];
    in lib.sort lib.lessThan (lib.unique deps);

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
      else if parsed.category == "templates" then
        "validate"
      else
        "build";
      # NixOS/Darwin configurations are top-level, not per-system
      attr = if parsed.category == "nixosConfigurations" || parsed.category
      == "darwinConfigurations" then
        ".#${parsed.name}"
      else
        ".#${parsed.category}.${system}.${parsed.name}";
      drvKey = attrMap.${jobName};
      needs = if parsed.category == "templates" then [ ] else findNeeds jobName;
      # Different build commands per category:
      # - apps: try .program first, fall back to string context extraction
      # - nixosConfigurations/darwinConfigurations: use nixos-rebuild build --flake
      # - templates: just check the template path exists
      # - everything else: standard nix build
      script = if parsed.category == "apps" then
        [
          ''
            nix build ${attr}.program --no-link --print-build-logs 2>/dev/null || nix build --no-link --print-build-logs "$(nix eval --raw --impure --expr 'builtins.head (builtins.attrNames (builtins.getContext (builtins.getFlake (toString ./.)).${parsed.category}.${system}.${parsed.name}.program))')"''
        ]
      else if parsed.category == "nixosConfigurations" then
        [ "nixos-rebuild build --flake ${attr} -L" ]
      else if parsed.category == "darwinConfigurations" then
        [ "darwin-rebuild build --flake ${attr} -L" ]
      else if parsed.category == "templates" then
        [ ''test -d "$(nix eval --raw .#templates.${parsed.name}.path)"'' ]
      else
        [ "nix build ${attr} --no-link --print-build-logs" ];
      baseJob = { inherit stage script; };
    in {
      name = jobName;
      value = baseJob // { inherit needs; };
    };

  # All jobs as an attrset
  jobs = lib.listToAttrs (map mkJob (builtins.attrNames attrMap));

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
    };
    "gitlab-ci:check" = {
      stage = "validate";
      script = [
        "set -xeo pipefail"
        "nix run .#gitlab-ci | tee .gitlab-ci.yml.new"
        "echo \"wrote .gitlab-ci.yml.new\""
        "diff -u .gitlab-ci.yml .gitlab-ci.yml.new || (echo 'ERROR: .gitlab-ci.yml is out of date. Run: nix run .#gitlab-ci > .gitlab-ci.yml' && exit 1)"
      ];
      needs = [ ];
    };
  };

  # Generated config before user customization
  generatedConfig = defaultConfig // jobs;

  # Apply gitlabConfig overlay:
  # - null: no customization
  # - function: receives generated config, returns final config
  # - attrset: merged on top of generated config
in
  if gitlabConfig == null then
    generatedConfig
  else if builtins.isFunction gitlabConfig then
    gitlabConfig generatedConfig
  else
    generatedConfig // gitlabConfig
