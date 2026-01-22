# gitlab-ci-attrmap.nix
#
# Pure Nix function that builds the attr -> derivation key mapping
# and dependency information.
# Called at eval time with the flake and list of output names.
#
{ lib, flake, system, packages, checks, devShells, apps }:

let
  # Extract derivation key from a derivation
  drvKey = drv:
    lib.removePrefix "/nix/store/"
    (builtins.unsafeDiscardStringContext (toString drv.drvPath));

  # Safely read a drv file, returning empty string on failure
  safeReadDrv = drvPath:
    let result = builtins.tryEval (builtins.readFile drvPath);
    in if result.success then result.value else "";

  # Get immediate input derivation paths by reading a .drv file
  getDepsFromDrvPath = drvPath:
    let
      drvContent = safeReadDrv drvPath;
      parts = builtins.split ''"/nix/store/([a-z0-9]+-[^"]+\.drv)"'' drvContent;
      extractMatches = lib.concatMap (x:
        if builtins.isList x && builtins.length x > 0 then
          [ (builtins.head x) ]
        else
          [ ]) parts;
    in extractMatches;

  # Extract derivation name (without hash) from a drv key like "abc123-foo-1.0.drv"
  drvName = key:
    let
      # Remove .drv suffix, then drop the hash prefix (32 chars + hyphen)
      withoutDrv = lib.removeSuffix ".drv" key;
      parts = lib.splitString "-" withoutDrv;
    in if builtins.length parts > 1 then
      lib.concatStringsSep "-" (lib.tail parts)
    else
      withoutDrv;

  # Build lookup tables for all job types (packages AND checks)
  # This allows checks to depend on other checks too

  # Package drv keys -> job name
  pkgDrvKeys = lib.listToAttrs (lib.concatMap (name:
    let drv = flake.packages.${system}.${name} or null;
    in if drv != null then [{
      name = drvKey drv;
      value = "packages:${name}";
    }] else
      [ ]) packages);

  # Check drv keys -> job name
  checkDrvKeys = lib.listToAttrs (lib.concatMap (name:
    let drv = flake.checks.${system}.${name} or null;
    in if drv != null then [{
      name = drvKey drv;
      value = "checks:${name}";
    }] else
      [ ]) checks);

  # Combined: all buildable job drv keys
  allJobDrvKeys = pkgDrvKeys // checkDrvKeys;

  # Package drv names -> job name (for name-based fallback matching)
  # Use a list to handle collisions - same name maps to multiple jobs
  pkgDrvNamesList = lib.concatMap (name:
    let drv = flake.packages.${system}.${name} or null;
    in if drv != null then [{
      drvN = drvName (drvKey drv);
      job = "packages:${name}";
      key = drvKey drv;
    }] else
      [ ]) packages;

  checkDrvNamesList = lib.concatMap (name:
    let drv = flake.checks.${system}.${name} or null;
    in if drv != null then [{
      drvN = drvName (drvKey drv);
      job = "checks:${name}";
      key = drvKey drv;
    }] else
      [ ]) checks;

  allDrvNamesList = pkgDrvNamesList ++ checkDrvNamesList;

  # Find job by drv key - exact match first, then name match with collision detection
  findJob = key:
    if allJobDrvKeys ? ${key} then {
      found = true;
      job = allJobDrvKeys.${key};
      ambiguous = false;
    } else
      let
        name = drvName key;
        matches = lib.filter (x: x.drvN == name) allDrvNamesList;
      in if builtins.length matches == 1 then {
        found = true;
        job = (builtins.head matches).job;
        ambiguous = false;
      } else if builtins.length matches > 1 then
      # Ambiguous - multiple jobs have same drv name, skip to be safe
      {
        found = false;
        job = null;
        ambiguous = true;
      } else {
        found = false;
        job = null;
        ambiguous = false;
      };

  # Get the canonical drv key for a job
  getJobDrvKey = jobName:
    let
      parts = lib.splitString ":" jobName;
      category = builtins.elemAt parts 0;
      name = builtins.elemAt parts 1;
      drv = flake.${category}.${system}.${name} or null;
    in if drv != null then drvKey drv else null;

  # Collect dependencies with memoization via visited set
  # Depth limit of 5 balances thoroughness vs performance
  maxDepth = 5;

  collectDeps = drvPath: depth: visited:
    let
      key = lib.removePrefix "/nix/store/" drvPath;
      match = findJob key;
    in if depth > maxDepth then
    # Stop at max depth
      [ ]
    else if builtins.elem key visited then
    # Already visited, avoid cycles
      [ ]
    else if match.found then
    # Found a job - this is a dependency
      let canonicalKey = getJobDrvKey match.job;
      in if canonicalKey != null then [ canonicalKey ] else [ ]
    else if match.ambiguous then
    # Ambiguous match - skip but warn via trace
      builtins.trace "gitlab-ci: ambiguous drv name match for ${key}, skipping"
      [ ]
    else
    # Not a known job - recurse into dependencies
      let
        immediateDeps = getDepsFromDrvPath drvPath;
        newVisited = visited ++ [ key ];
      in lib.concatMap
      (dep: collectDeps "/nix/store/${dep}" (depth + 1) newVisited)
      immediateDeps;

  # Get all dependencies for a derivation (excluding self)
  getAllDeps = drv:
    let
      drvPath = builtins.unsafeDiscardStringContext (toString drv.drvPath);
      selfKey = lib.removePrefix "/nix/store/" drvPath;
      # Start recursion from immediate deps (skip self at depth 0)
      immediateDeps = getDepsFromDrvPath drvPath;
      allDeps =
        lib.concatMap (dep: collectDeps "/nix/store/${dep}" 0 [ selfKey ])
        immediateDeps;
    in lib.unique allDeps;

  # Get all dependencies from a drv path (for apps)
  # Also checks if the root drv itself is a known job
  getAllDepsFromPath = drvPath:
    let
      key = lib.removePrefix "/nix/store/" drvPath;
      rootMatch = findJob key;
      rootDep = if rootMatch.found then
        let canonicalKey = getJobDrvKey rootMatch.job;
        in if canonicalKey != null then [ canonicalKey ] else [ ]
      else
        [ ];
      immediateDeps = getDepsFromDrvPath drvPath;
      allDeps = lib.concatMap (dep: collectDeps "/nix/store/${dep}" 0 [ key ])
        immediateDeps;
    in lib.unique (rootDep ++ allDeps);

  # Build attrmap entry for a category derivation
  mkCategoryEntry = category: name:
    let drv = flake.${category}.${system}.${name} or null;
    in if drv != null then [{
      name = "${category}:${name}";
      value = {
        key = drvKey drv;
        deps = getAllDeps drv;
      };
    }] else
      [ ];

  # Build attrmap for apps (extract derivation from program string context)
  mkAppEntry = name:
    let
      app = flake.apps.${system}.${name} or null;
      result = builtins.tryEval (if app != null then
        let
          context = builtins.getContext app.program;
          ctxPath = lib.head (lib.attrNames context);
          key = lib.removePrefix "/nix/store/" ctxPath;
          deps = getAllDepsFromPath ctxPath;
        in [{
          name = "apps:${name}";
          value = { inherit key deps; };
        }]
      else
        [ ]);
    in if result.success then result.value else [ ];

  # Combined attrmap with deps
  attrMapWithDeps = lib.listToAttrs
    (lib.concatMap (mkCategoryEntry "packages") packages
      ++ lib.concatMap (mkCategoryEntry "checks") checks
      ++ lib.concatMap (mkCategoryEntry "devShells") devShells
      ++ lib.concatMap mkAppEntry apps);

in {
  # attrMap: jobName -> drvKey
  attrMap = lib.mapAttrs (_: v: v.key) attrMapWithDeps;

  # All job drv keys for dependency resolution (packages + checks)
  pkgDrvs = allJobDrvKeys;

  # Deps per job (for needs calculation)
  deps = lib.mapAttrs (_: v: v.deps) attrMapWithDeps;
}
