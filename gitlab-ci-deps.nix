# gitlab-ci-deps.nix
#
# Pure Nix function to extract drv keys from flake outputs.
# Called by the shell script with flakeUrl and system as arguments.
#
# Transitive dependency computation is handled by the shell script via
# nix-store -qR (fast SQLite lookup against the local Nix store DB).
#
{ flakeUrl ? null, flake ? builtins.getFlake flakeUrl, system }:

let
  lib = (builtins.getFlake "nixpkgs").lib;

  drvKey = drv:
    lib.removePrefix "/nix/store/"
    (builtins.unsafeDiscardStringContext (toString drv.drvPath));

  appKey = app:
    let
      ctx = builtins.getContext app.program;
      keys = lib.attrNames ctx;
    in if keys == [ ] then
      ""
    else
      lib.removePrefix "/nix/store/" (lib.head keys);

  # Dep computation moved to shell script via nix-store -qR
  mkConfigInfo = _: cfg: { key = drvKey cfg.config.system.build.toplevel; };

  # Filter configurations by system (nixos = linux, darwin = darwin)
  filterConfigsBySystem = configs: expectedSystem:
    lib.filterAttrs (_: cfg:
      let
        cfgSystem =
          let primary = cfg.pkgs.stdenv.hostPlatform.system or null;
          in if primary != null then primary
             else cfg.config.nixpkgs.system or null;
      in cfgSystem == expectedSystem) configs;

  packages = lib.mapAttrs (_: drv: { key = drvKey drv; })
    (flake.packages.${system} or { });
  checks = lib.mapAttrs (_: drv: { key = drvKey drv; })
    (flake.checks.${system} or { });
  devShells = lib.mapAttrs (_: drv: { key = drvKey drv; })
    (flake.devShells.${system} or { });
  apps = lib.mapAttrs (_: app: { key = appKey app; })
    (flake.apps.${system} or { });

  nixosConfigurations = lib.mapAttrs mkConfigInfo
    (filterConfigsBySystem (flake.nixosConfigurations or { }) system);

  darwinConfigurations = lib.mapAttrs mkConfigInfo
    (filterConfigsBySystem (flake.darwinConfigurations or { }) system);

  # Templates are not derivations — synthetic key (no drv)
  templates = lib.mapAttrs (name: _tmpl: {
    key = "template-${name}";
  }) (flake.templates or { });

in {
  inherit packages checks devShells apps nixosConfigurations
    darwinConfigurations templates;
}