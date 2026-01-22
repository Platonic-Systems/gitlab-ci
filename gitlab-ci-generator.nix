# gitlab-ci-generator.nix
#
# Pure Nix function that generates GitLab CI config as an attribute set.
# The result is serialized to JSON, then converted to YAML by the caller.
#
{ lib, system, attrMapJson, derivationsJson, gitlabConfigJson ? "{}", }:

let
  # attrMapJson: { "packages:foo": "<drv-key>", "checks:bar": "<drv-key>", ... }
  attrMap = builtins.fromJSON attrMapJson;

  # derivationsJson: { "derivations": { "<drv-key>": { inputs: ... } } }
  rawDerivations = builtins.fromJSON derivationsJson;

  # Normalize to consistent format with drv keys (strip /nix/store/ if present)
  drvs = let
    raw = rawDerivations.derivations or rawDerivations;
    stripPrefix = k: lib.removePrefix "/nix/store/" k;
  in lib.mapAttrs' (k: v: {
    name = stripPrefix k;
    value = v;
  }) raw;

  # Category predicates
  isPackage = name: lib.hasPrefix "packages:" name;

  # Build reverse map: drv key -> job name (only for packages)
  packageDrvToJob = lib.listToAttrs (lib.concatMap (jobName:
    let drvKey = attrMap.${jobName};
    in if drvKey == null then
      [ ]
    else [{
      name = drvKey;
      value = jobName;
    }]) (builtins.filter isPackage (builtins.attrNames attrMap)));

  # Get input drv keys for a derivation
  getInputDrvs = drvKey:
    if drvKey == null || !(drvs ? ${drvKey}) then
      [ ]
    else
      let
        drv = drvs.${drvKey};
        inputDrvs = drv.inputs.drvs or drv.inputDrvs or { };
        inputKeys = builtins.attrNames inputDrvs;
      in map (k: lib.removePrefix "/nix/store/" k) inputKeys;

  # Find which packages a derivation depends on
  findNeeds = drvKey:
    let
      inputs = getInputDrvs drvKey;
      needs = builtins.filter (i: packageDrvToJob ? ${i}) inputs;
    in lib.sort lib.lessThan (lib.unique (map (i: packageDrvToJob.${i}) needs));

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
      needs = findNeeds drvKey;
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
