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

  # Get all input derivation paths from a derivation's build inputs
  # This looks at buildInputs, nativeBuildInputs, propagatedBuildInputs etc.
  getDrvDeps = drv:
    let
      # Collect all input attributes that might contain derivations
      inputAttrs = [
        (drv.buildInputs or [ ])
        (drv.nativeBuildInputs or [ ])
        (drv.propagatedBuildInputs or [ ])
        (drv.propagatedNativeBuildInputs or [ ])
      ];
      allInputs = lib.concatLists inputAttrs;
      # Get context from stringifying all inputs
      inputStr = toString allInputs;
      context = builtins.getContext inputStr;
    in map (p: lib.removePrefix "/nix/store/" p) (lib.attrNames context);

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

  # Build attrmap for apps (extract derivation from program string context)
  mkAppEntry = name:
    let app = flake.apps.${system}.${name} or null;
    in if app != null then
      let
        context = builtins.getContext app.program;
        ctxPath = lib.head (lib.attrNames context);
        key = lib.removePrefix "/nix/store/" ctxPath;
      in [{
        name = "apps:${name}";
        value = {
          inherit key;
          deps =
            map (p: lib.removePrefix "/nix/store/" p) (lib.attrNames context);
        };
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
