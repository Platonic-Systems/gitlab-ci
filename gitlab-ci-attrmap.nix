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

  # All package derivation keys (for dependency lookup)
  pkgDrvKeys = lib.listToAttrs (lib.concatMap (name:
    let drv = flake.packages.${system}.${name} or null;
    in if drv != null then [{
      name = drvKey drv;
      value = "packages:${name}";
    }] else
      [ ]) packages);

  # Collect package dependencies with limited depth to avoid performance issues
  # depth 0 = just immediate deps, depth 1 = one level of transitive, etc.
  maxDepth = 3;

  collectPackageDeps = drvPath: depth: visited:
    let key = lib.removePrefix "/nix/store/" drvPath;
    in if depth > maxDepth then
    # Stop at max depth
      [ ]
    else if builtins.elem key visited then
    # Already visited, avoid cycles
      [ ]
    else if depth > 0 && pkgDrvKeys ? ${key} then
    # This is a package (and not the root) - it's a dependency, don't recurse further
      [ key ]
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
  getAllPackageDepsFromPath = drvPath:
    let allDeps = collectPackageDeps drvPath 0 [ ];
    in lib.unique allDeps;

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
