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

  # Get all input derivation paths by reading the .drv file
  # Uses builtins.split to find all .drv paths in the file
  getDrvDeps = drv:
    let
      drvContent = builtins.readFile drv.drvPath;
      # Split on .drv paths - captures the hash-name part
      parts = builtins.split ''"/nix/store/([a-z0-9]+-[^"]+\.drv)"'' drvContent;
      # Extract matched groups (lists in the result)
      extractMatches = lib.concatMap (x:
        if builtins.isList x && builtins.length x > 0 then
          [ (builtins.head x) ]
        else
          [ ]) parts;
    in extractMatches;

  # All package derivations (for dependency lookup)
  pkgDrvs = lib.listToAttrs (lib.concatMap (name:
    let drv = flake.packages.${system}.${name} or null;
    in if drv != null then [{
      name = drvKey drv;
      value = "packages:${name}";
    }] else
      [ ]) packages);

  # Build attrmap entry for a category derivation
  mkCategoryEntry = category: name:
    let drv = flake.${category}.${system}.${name} or null;
    in if drv != null then [{
      name = "${category}:${name}";
      value = {
        key = drvKey drv;
        deps = getDrvDeps drv;
      };
    }] else
      [ ];

  # Get deps by reading a .drv file path directly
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

  # Build attrmap for apps (extract derivation from program string context)
  mkAppEntry = name:
    let app = flake.apps.${system}.${name} or null;
    in if app != null then
      let
        context = builtins.getContext app.program;
        ctxPath = lib.head (lib.attrNames context);
        key = lib.removePrefix "/nix/store/" ctxPath;
        # Read the app's drv file to get its actual input dependencies
        deps = getDepsFromDrvPath ctxPath;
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
  inherit pkgDrvs;

  # Deps per job (for needs calculation)
  deps = lib.mapAttrs (_: v: v.deps) attrMapWithDeps;
}
