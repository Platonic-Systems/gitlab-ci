# gitlab-ci-deps.nix
#
# Pure Nix function to compute drv keys and transitive dependencies.
# Called by the shell script with flakeUrl and system as arguments.
#
{ flakeUrl, system, maxDepth ? 5 }:

let
  lib = (builtins.getFlake "nixpkgs").lib;
  flake = builtins.getFlake flakeUrl;

  drvKey = drv:
    lib.removePrefix "/nix/store/"
    (builtins.unsafeDiscardStringContext (toString drv.drvPath));

  appKey = app:
    let
      ctx = builtins.getContext app.program;
      keys = lib.attrNames ctx;
      # Handle case where app.program might not have expected context
    in if keys == [ ] then
      ""
    else
      lib.removePrefix "/nix/store/" (lib.head keys);

  # Get direct drv deps from a derivation path
  # Regex handles:
  #   - Standard nix store paths: "/nix/store/abc123...-name.drv"
  #   - Paths with special chars in name (except quotes)
  #   - Both 32-char hashes (standard) and potential future changes
  getDeps = drvPath:
    let
      content = builtins.tryEval (builtins.readFile drvPath);
      # Match quoted nix store drv paths - hash is 32 lowercase alphanumeric
      # Name can contain anything except quotes, must end in .drv
      regex = ''"/nix/store/([a-z0-9]{32}-[^"]+\.drv)"'';
      parts =
        if content.success then builtins.split regex content.value else [ ];
    in lib.concatMap (x:
      if builtins.isList x && builtins.length x > 0 then
        [ (builtins.head x) ]
      else
        [ ]) parts;

  # BFS-style collection with configurable depth
  # Uses iterative approach to avoid stack overflow on deep hierarchies
  collectDeps = drvPath:
    let
      # Iteratively collect deps up to maxDepth levels
      # Each iteration: get deps of all drvs found in previous level
      iterate = { depth, seen, frontier }:
        if depth >= maxDepth || frontier == [ ] then
          seen
        else
          let
            newDeps = lib.concatMap (d: getDeps "/nix/store/${d}") frontier;
            # Only process deps we haven't seen yet (avoid cycles, improve perf)
            unseenDeps = lib.filter (d: !(builtins.elem d seen)) newDeps;
          in iterate {
            depth = depth + 1;
            seen = seen ++ unseenDeps;
            frontier = unseenDeps;
          };

      initialDeps = getDeps drvPath;
    in lib.unique (iterate {
      depth = 1;
      seen = initialDeps;
      frontier = initialDeps;
    });

  # Build job info with deps
  mkJobInfo = _category: _name: drv:
    let
      key = drvKey drv;
      deps = collectDeps drv.drvPath;
    in { inherit key deps; };

  mkAppInfo = _name: app:
    let
      key = appKey app;
      # Apps have a .drv key, compute deps from that drv
      deps = collectDeps "/nix/store/${key}";
    in { inherit key deps; };

  # NixOS/Darwin configurations are top-level (not per-system)
  # We build .config.system.build.toplevel for each
  mkConfigInfo = _name: cfg:
    let
      drv = cfg.config.system.build.toplevel;
      key = drvKey drv;
      deps = collectDeps drv.drvPath;
    in { inherit key deps; };

  # Filter configurations by system (nixos = linux, darwin = darwin)
  filterConfigsBySystem = configs: expectedSystem:
    lib.filterAttrs (_: cfg:
      let
        cfgSystem =
          cfg.pkgs.stdenv.hostPlatform.system or cfg.config.nixpkgs.system or null;
      in cfgSystem == expectedSystem) configs;

  packages = lib.mapAttrs (n: drv: mkJobInfo "packages" n drv)
    (flake.packages.${system} or { });
  checks = lib.mapAttrs (n: drv: mkJobInfo "checks" n drv)
    (flake.checks.${system} or { });
  devShells = lib.mapAttrs (n: drv: mkJobInfo "devShells" n drv)
    (flake.devShells.${system} or { });
  apps = lib.mapAttrs (n: app: mkAppInfo n app) (flake.apps.${system} or { });

  # NixOS configurations (filter to current system - typically x86_64-linux or aarch64-linux)
  nixosConfigurations = lib.mapAttrs mkConfigInfo
    (filterConfigsBySystem (flake.nixosConfigurations or { }) system);

  # Darwin configurations (filter to current system - typically aarch64-darwin or x86_64-darwin)
  darwinConfigurations = lib.mapAttrs mkConfigInfo
    (filterConfigsBySystem (flake.darwinConfigurations or { }) system);

  # Templates are not derivations - just record their names
  # The job will instantiate the template and run flake check
  templates = lib.mapAttrs (name: _tmpl: {
    key = "template-${name}"; # Synthetic key for templates (no drv)
    deps = [ ]; # Templates have no derivation dependencies
  }) (flake.templates or { });

in {
  inherit packages checks devShells apps nixosConfigurations
    darwinConfigurations templates;
}
