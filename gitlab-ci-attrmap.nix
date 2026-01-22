# gitlab-ci-attrmap.nix
#
# Pure Nix function that builds the attr -> derivation key mapping.
# Called at eval time with the flake and list of output names.
#
{ lib, flake, system, packages, checks, devShells, apps }:

let
  # Extract derivation key from a derivation
  drvKey = drv:
    lib.removePrefix "/nix/store/"
    (builtins.unsafeDiscardStringContext (toString drv.drvPath));

  # Build attrmap for a category of derivations
  categoryAttrs = category: names:
    let outputs = flake.${category}.${system} or { };
    in lib.listToAttrs (lib.concatMap (name:
      if outputs ? ${name} then [{
        name = "${category}:${name}";
        value = drvKey outputs.${name};
      }] else
        [ ]) names);

  # Build attrmap for apps (extract derivation from program string context)
  appAttrs = lib.listToAttrs (lib.concatMap (name:
    let app = flake.apps.${system}.${name} or null;
    in if app != null then
      let
        context = builtins.getContext app.program;
        ctxPath = lib.head (lib.attrNames context);
        key = lib.removePrefix "/nix/store/" ctxPath;
      in [{
        name = "apps:${name}";
        value = key;
      }]
    else
      [ ]) apps);

in categoryAttrs "packages" packages // categoryAttrs "checks" checks
// categoryAttrs "devShells" devShells // appAttrs
