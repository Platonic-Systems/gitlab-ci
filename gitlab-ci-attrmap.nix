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

  # Get immediate input derivation paths by reading a .drv file
  getDepsFromDrvPath = drvPath:
    let
      drvContent = builtins.readFile drvPath;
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

  # All package derivation keys (for dependency lookup by exact key)
  pkgDrvKeys = lib.listToAttrs (lib.concatMap (name:
    let drv = flake.packages.${system}.${name} or null;
    in if drv != null then [{
      name = drvKey drv;
      value = "packages:${name}";
    }] else
      [ ]) packages);

  # All package derivation names (for dependency lookup by name when hash differs)
  pkgDrvNames = lib.listToAttrs (lib.concatMap (name:
    let drv = flake.packages.${system}.${name} or null;
    in if drv != null then [{
      name = drvName (drvKey drv);
      value = "packages:${name}";
    }] else
      [ ]) packages);

  # Check if a drv key matches a package (by exact key or by name)
  findPackageJob = key:
    if pkgDrvKeys ? ${key} then
      pkgDrvKeys.${key}
    else
      let name = drvName key;
      in if pkgDrvNames ? ${name} then pkgDrvNames.${name} else null;

  # Collect package dependencies with limited depth to avoid performance issues
  # depth 0 = just immediate deps, depth 1 = one level of transitive, etc.
  maxDepth = 3;

  collectPackageDeps = drvPath: depth: visited:
    let
      key = lib.removePrefix "/nix/store/" drvPath;
      matchedPkg = findPackageJob key;
    in if depth > maxDepth then
    # Stop at max depth
      [ ]
    else if builtins.elem key visited then
    # Already visited, avoid cycles
      [ ]
    else if depth > 0 && matchedPkg != null then
    # This is a package (and not the root) - it's a dependency, don't recurse further
    # Return the matched package's drv key (from pkgDrvKeys) for consistent lookup
      [
        (drvKey
          flake.packages.${system}.${lib.removePrefix "packages:" matchedPkg})
      ]
    else
    # Not a package (or is the root) - recurse into its dependencies
      let
        immediateDeps = getDepsFromDrvPath drvPath;
        newVisited = visited ++ [ key ];
      in lib.concatMap
      (dep: collectPackageDeps "/nix/store/${dep}" (depth + 1) newVisited)
      immediateDeps;

  # Get all transitive package dependencies for a derivation (excluding self)
  getAllPackageDeps = drv:
    let
      drvPath = builtins.unsafeDiscardStringContext (toString drv.drvPath);
      selfKey = lib.removePrefix "/nix/store/" drvPath;
      allDeps = collectPackageDeps drvPath 0 [ ];
    in lib.filter (d: d != selfKey) (lib.unique allDeps);

  # Get all transitive package dependencies from a drv path
  # Also checks if the root drv itself is a package
  getAllPackageDepsFromPath = drvPath:
    let
      key = lib.removePrefix "/nix/store/" drvPath;
      rootMatch = findPackageJob key;
      rootPkg = if rootMatch != null then
        [
          (drvKey
            flake.packages.${system}.${lib.removePrefix "packages:" rootMatch})
        ]
      else
        [ ];
      allDeps = collectPackageDeps drvPath 0 [ ];
    in lib.unique (rootPkg ++ allDeps);

  # Build attrmap entry for a category derivation
  mkCategoryEntry = category: name:
    let drv = flake.${category}.${system}.${name} or null;
    in if drv != null then [{
      name = "${category}:${name}";
      value = {
        key = drvKey drv;
        deps = getAllPackageDeps drv;
      };
    }] else
      [ ];

  # Build attrmap for apps (extract derivation from program string context)
  mkAppEntry = name:
    let app = flake.apps.${system}.${name} or null;
    in if app != null then
      let
        context = builtins.getContext app.program;
        ctxPath = lib.head (lib.attrNames context);
        key = lib.removePrefix "/nix/store/" ctxPath;
        # Get all transitive package dependencies
        deps = getAllPackageDepsFromPath ctxPath;
      in [{
        name = "apps:${name}";
        value = { inherit key deps; };
      }]
    else
      [ ];

  # Combined attrmap with deps
  attrMapWithDeps = lib.listToAttrs
    (lib.concatMap (mkCategoryEntry "packages") packages
      ++ lib.concatMap (mkCategoryEntry "checks") checks
      ++ lib.concatMap (mkCategoryEntry "devShells") devShells
      ++ lib.concatMap mkAppEntry apps);

in {
  # attrMap: jobName -> drvKey
  attrMap = lib.mapAttrs (_: v: v.key) attrMapWithDeps;

  # Package drv keys for dependency resolution
  pkgDrvs = pkgDrvKeys;

  # Deps per job (for needs calculation)
  deps = lib.mapAttrs (_: v: v.deps) attrMapWithDeps;
}
