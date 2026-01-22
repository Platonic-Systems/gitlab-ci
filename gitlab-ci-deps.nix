# gitlab-ci-deps.nix
#
# Pure Nix function to compute drv keys and transitive dependencies.
# Called by the shell script with flakeUrl and system as arguments.
#
{ flakeUrl, system }:

let
  lib = (builtins.getFlake "nixpkgs").lib;
  flake = builtins.getFlake flakeUrl;

  drvKey = drv:
    lib.removePrefix "/nix/store/"
    (builtins.unsafeDiscardStringContext (toString drv.drvPath));
  appKey = app:
    let ctx = builtins.getContext app.program;
    in lib.removePrefix "/nix/store/" (lib.head (lib.attrNames ctx));

  # Get direct drv deps from a derivation path (memoized via let-binding)
  getDeps = drvPath:
    let
      content = builtins.tryEval (builtins.readFile drvPath);
      regex = ''"/nix/store/([a-z0-9]{32}-[^"]+\.drv)"'';
      parts =
        if content.success then builtins.split regex content.value else [ ];
    in lib.concatMap (x:
      if builtins.isList x && builtins.length x > 0 then
        [ (builtins.head x) ]
      else
        [ ]) parts;

  # BFS-style collection to avoid deep recursion, depth 2 only
  collectDeps = drvPath:
    let
      level1 = getDeps drvPath;
      level2 = lib.concatMap (d: getDeps "/nix/store/${d}") level1;
      level3 = lib.concatMap (d: getDeps "/nix/store/${d}") level2;
    in lib.unique (level1 ++ level2 ++ level3);

  # Build job info with deps
  mkJobInfo = category: name: drv:
    let
      key = drvKey drv;
      deps = collectDeps drv.drvPath;
    in { inherit key deps; };

  mkAppInfo = name: app:
    let
      key = appKey app;
      # Apps have a .drv key, compute deps from that drv
      deps = collectDeps "/nix/store/${key}" 0;
    in { inherit key deps; };

  packages = lib.mapAttrs (n: drv: mkJobInfo "packages" n drv)
    (flake.packages.${system} or { });
  checks = lib.mapAttrs (n: drv: mkJobInfo "checks" n drv)
    (flake.checks.${system} or { });
  devShells = lib.mapAttrs (n: drv: mkJobInfo "devShells" n drv)
    (flake.devShells.${system} or { });
  apps = lib.mapAttrs (n: app: mkAppInfo n app) (flake.apps.${system} or { });
in { inherit packages checks devShells apps; }
