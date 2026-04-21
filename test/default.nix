# test/default.nix
#
# Test suite for gitlab-ci.nix dependency matching and job generation.
#
# Local fixture tests verify the matching logic (key→job resolution, priority,
# self-reference filtering) using hand-crafted fixture data.
# Integration tests evaluate real flake fixtures, compute transitive deps
# by reading .drv files (simulating nix-store -qR), and verify end-to-end.
# Generator tests verify gitlab-ci-generator.nix output structure and overlays.
#
{ pkgs ? import <nixpkgs> { } }:

let
  lib = pkgs.lib;

  # Import the deps extraction module (for integration testing against fixtures)
  computeDeps = import ../gitlab-ci-deps.nix;

  # Simulate the shell script's exact key matching logic
  # Returns the job names that would be in "needs" for a given job
  matchDeps = { result, category, jobName }:
    let
      jobInfo = result.${category}.${jobName} or { deps = [ ]; };
      deps = jobInfo.deps or [ ];

      # Build KEY_TO_JOB map for ALL categories
      # Order matters: later entries overwrite earlier for same drv key
      #
      # Priority (lowest to highest):
      # 1. checks (non-default)
      # 2. devShells (non-default)
      # 3. apps (non-default)
      # 4. packages (non-default)
      # 5. checks:default, devShells:default, apps:default
      # 6. packages:default (highest priority)
      # 7. nixosConfigurations, darwinConfigurations (no defaults)

      mkCategoryMap = cat: data:
        lib.mapAttrs' (n: v: lib.nameValuePair v.key "${cat}:${n}")
        (lib.filterAttrs (n: _: n != "default") data);

      mkDefaultMap = cat: data:
        if data ? default then {
          ${data.default.key} = "${cat}:default";
        } else
          { };

      checksMap = mkCategoryMap "checks" (result.checks or { });
      devShellsMap = mkCategoryMap "devShells" (result.devShells or { });
      appsMap = mkCategoryMap "apps" (result.apps or { });
      packagesMap = mkCategoryMap "packages" (result.packages or { });
      nixosConfigsMap =
        mkCategoryMap "nixosConfigurations" (result.nixosConfigurations or { });
      darwinConfigsMap = mkCategoryMap "darwinConfigurations"
        (result.darwinConfigurations or { });

      checksDefault = mkDefaultMap "checks" (result.checks or { });
      devShellsDefault = mkDefaultMap "devShells" (result.devShells or { });
      appsDefault = mkDefaultMap "apps" (result.apps or { });
      packagesDefault = mkDefaultMap "packages" (result.packages or { });

      # Merge in priority order (later wins)
      keyToJob = checksMap // devShellsMap // appsMap // packagesMap
        // nixosConfigsMap // darwinConfigsMap // checksDefault
        // devShellsDefault // appsDefault // packagesDefault;

      # Match deps using exact key only
      matchedJobs = lib.filter (j: j != "${category}:${jobName}") (lib.concatMap
        (depKey: if keyToJob ? ${depKey} then [ keyToJob.${depKey} ] else [ ])
        deps);
    in lib.unique matchedJobs;

  # ============================================================================
  # INTEGRATION TEST HELPERS
  # Simulate nix-store -qR by reading .drv files (fine for small test fixtures)
  # ============================================================================

  # Extract .drv references from a .drv file
  extractDrvRefs = drvStorePath:
    let
      content = builtins.readFile drvStorePath;
      parts = builtins.tail (lib.splitString "/nix/store/" content);
      extractDrv = part:
        let
          matched = builtins.match "([a-z0-9]{32}-[^\"]+\\.drv).*" part;
        in if matched != null then
          "/nix/store/${builtins.head matched}"
        else
          null;
    in lib.unique
    (builtins.filter (p: p != null && p != drvStorePath) (map extractDrv parts));

  # Compute transitive .drv closure (simulates nix-store -qR | grep .drv)
  computeTransitiveDeps = key:
    let
      startPath = "/nix/store/${key}";
      closure = builtins.genericClosure {
        startSet = map (p: { key = p; }) (extractDrvRefs startPath);
        operator = item: map (p: { key = p; }) (extractDrvRefs item.key);
      };
    in map (item: lib.removePrefix "/nix/store/" item.key) closure;

  # Evaluate ALL fixture flakes at once and force their .drv files to exist
  # before any computeTransitiveDeps call tries to readFile them.
  #
  # Nix lazy evaluation can interleave .drv creation (via builtins.getFlake +
  # .drvPath access) with .drv reading (via builtins.readFile in
  # computeTransitiveDeps) ACROSS fixtures, hitting store paths that don't
  # exist yet. The fix: evaluate ALL fixtures in a single deepSeq barrier,
  # then make all dep computation depend on that barrier.
  allFixtureResults = let
    evalFixture = name:
      computeDeps {
        flakeUrl = "path:${toString (fixturesDir + "/${name}")}";
        system = "x86_64-linux";
      };
    results = {
      chain = evalFixture "chain";
      check-chain = evalFixture "check-chain";
      minimal = evalFixture "minimal";
      shared-name = evalFixture "shared-name";
      with-templates = evalFixture "with-templates";
      app-with-deps = evalFixture "app-with-deps";
      package-alias = evalFixture "package-alias";
      shared-drv-name = evalFixture "shared-drv-name";
    };
  in builtins.deepSeq results results;

  # Build a testFlake result from a pre-evaluated fixture
  testFlake = fixtureName:
    let
      rawResult = allFixtureResults.${fixtureName};
      injectDeps = data:
        lib.mapAttrs (_: info:
          info // {
            deps = if info.key == "" || lib.hasPrefix "template-" info.key then
              [ ]
            else
              computeTransitiveDeps info.key;
          }) data;
    in {
      packages = injectDeps (rawResult.packages or { });
      checks = injectDeps (rawResult.checks or { });
      devShells = injectDeps (rawResult.devShells or { });
      apps = injectDeps (rawResult.apps or { });
      nixosConfigurations =
        injectDeps (rawResult.nixosConfigurations or { });
      darwinConfigurations =
        injectDeps (rawResult.darwinConfigurations or { });
      templates = injectDeps (rawResult.templates or { });
    };

  # ============================================================================
  # LOCAL FIXTURE TESTS
  # These test the matching logic directly without needing flake evaluation
  # ============================================================================

  # ---------------------------------------------------------------------------
  # FIXTURE: minimal
  # Basic case - package and check are completely independent
  # ---------------------------------------------------------------------------
  fixture-minimal = {
    packages = {
      hello = {
        key = "abc123-hello.drv";
        deps = [ "xyz789-coreutils.drv" ];
      };
      default = {
        key = "abc123-hello.drv";
        deps = [ "xyz789-coreutils.drv" ];
      };
    };
    checks = {
      test-hello = {
        key = "def456-test-hello.drv";
        deps = [ "xyz789-coreutils.drv" ];
      };
    };
    apps = { };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: shared-drv-name
  # Package and check have SAME NAME but DIFFERENT drv hashes
  # This is the critical edge case - name-based matching would incorrectly link them
  # ---------------------------------------------------------------------------
  fixture-shared-drv-name = {
    packages = {
      myapp = {
        key = "aaa111-myapp-0.0.0.drv";
        deps = [ "xyz-gcc.drv" ];
      };
      default = {
        key = "aaa111-myapp-0.0.0.drv";
        deps = [ "xyz-gcc.drv" ];
      };
    };
    checks = {
      # Same name "myapp-0.0.0" but different hash - check actually depends on package
      myapp = {
        key = "bbb222-myapp-0.0.0.drv";
        deps = [ "xyz-gcc.drv" "aaa111-myapp-0.0.0.drv" ];
      };
    };
    apps = { };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: package-alias
  # default and named package pointing to same drv
  # packages:default should win in KEY_TO_JOB
  # ---------------------------------------------------------------------------
  fixture-package-alias = {
    packages = {
      mylib = {
        key = "ccc333-mylib.drv";
        deps = [ "xyz-bash.drv" ];
      };
      default = {
        key = "ccc333-mylib.drv";
        deps = [ "xyz-bash.drv" ];
      };
    };
    checks = {
      test-mylib = {
        key = "ddd444-test-mylib.drv";
        deps = [ "ccc333-mylib.drv" ];
      };
    };
    apps = { };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: nested-chain
  # Linear dependency chain: app -> pkgA -> pkgB -> pkgC -> pkgD
  # Tests transitive dependency resolution through multiple levels
  # ---------------------------------------------------------------------------
  fixture-nested-chain = {
    packages = {
      pkgD = {
        key = "d000-pkgD.drv";
        deps = [ "sys-glibc.drv" ];
      };
      pkgC = {
        key = "c000-pkgC.drv";
        deps = [ "d000-pkgD.drv" "sys-glibc.drv" ];
      };
      pkgB = {
        key = "b000-pkgB.drv";
        deps = [ "c000-pkgC.drv" "sys-glibc.drv" ];
      };
      pkgA = {
        key = "a000-pkgA.drv";
        deps = [ "b000-pkgB.drv" "sys-glibc.drv" ];
      };
      default = {
        key = "a000-pkgA.drv";
        deps = [ "b000-pkgB.drv" "sys-glibc.drv" ];
      };
    };
    checks = {
      test-chain = {
        key = "t000-test-chain.drv";
        # Check depends on pkgA which transitively pulls in B, C, D
        deps =
          [ "a000-pkgA.drv" "b000-pkgB.drv" "c000-pkgC.drv" "d000-pkgD.drv" ];
      };
    };
    apps = {
      myapp = {
        key = "a000-pkgA.drv";
        deps = [ "b000-pkgB.drv" "sys-glibc.drv" ];
      };
    };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: diamond-deps
  # Diamond dependency pattern:
  #        pkgA
  #       /    \
  #    pkgB    pkgC
  #       \    /
  #        pkgD
  # Tests that shared transitive deps are handled correctly
  # ---------------------------------------------------------------------------
  fixture-diamond-deps = {
    packages = {
      pkgD = {
        key = "d111-pkgD.drv";
        deps = [ "sys-core.drv" ];
      };
      pkgB = {
        key = "b111-pkgB.drv";
        deps = [ "d111-pkgD.drv" "sys-core.drv" ];
      };
      pkgC = {
        key = "c111-pkgC.drv";
        deps = [ "d111-pkgD.drv" "sys-core.drv" ];
      };
      pkgA = {
        key = "a111-pkgA.drv";
        deps =
          [ "b111-pkgB.drv" "c111-pkgC.drv" "d111-pkgD.drv" "sys-core.drv" ];
      };
      default = {
        key = "a111-pkgA.drv";
        deps =
          [ "b111-pkgB.drv" "c111-pkgC.drv" "d111-pkgD.drv" "sys-core.drv" ];
      };
    };
    checks = {
      test-diamond = {
        key = "t111-test.drv";
        deps =
          [ "a111-pkgA.drv" "b111-pkgB.drv" "c111-pkgC.drv" "d111-pkgD.drv" ];
      };
    };
    apps = { };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: build-inputs
  # Package depends on another via buildInputs (direct dependency)
  # Simulates: pkgs.stdenv.mkDerivation { buildInputs = [ otherPkg ]; }
  # ---------------------------------------------------------------------------
  fixture-build-inputs = {
    packages = {
      # libfoo is a library
      libfoo = {
        key = "foo000-libfoo.drv";
        deps = [ "sys-gcc.drv" ];
      };
      # myapp uses libfoo in buildInputs
      myapp = {
        key = "app000-myapp.drv";
        # Direct dep on libfoo.drv because it's in buildInputs
        deps = [ "foo000-libfoo.drv" "sys-gcc.drv" "sys-stdenv.drv" ];
      };
      default = {
        key = "app000-myapp.drv";
        deps = [ "foo000-libfoo.drv" "sys-gcc.drv" "sys-stdenv.drv" ];
      };
    };
    checks = {
      test-myapp = {
        key = "tst000-test.drv";
        deps = [ "app000-myapp.drv" "foo000-libfoo.drv" ];
      };
    };
    apps = { };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: string-interpolation
  # Package depends on another via string interpolation: "${pkg}/bin/foo"
  # This creates a runtime dependency captured in the drv
  # ---------------------------------------------------------------------------
  fixture-string-interpolation = {
    packages = {
      # helper is a script we want to call
      helper = {
        key = "hlp000-helper.drv";
        deps = [ "sys-bash.drv" ];
      };
      # wrapper uses ${helper}/bin/helper in its script
      wrapper = {
        key = "wrp000-wrapper.drv";
        # String interpolation creates direct dep
        deps = [ "hlp000-helper.drv" "sys-bash.drv" ];
      };
      default = {
        key = "wrp000-wrapper.drv";
        deps = [ "hlp000-helper.drv" "sys-bash.drv" ];
      };
    };
    checks = { };
    apps = {
      # App program is "${wrapper}/bin/wrapper"
      wrapper = {
        key = "wrp000-wrapper.drv";
        deps = [ "hlp000-helper.drv" "sys-bash.drv" ];
      };
      default = {
        key = "wrp000-wrapper.drv";
        deps = [ "hlp000-helper.drv" "sys-bash.drv" ];
      };
    };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: multi-check-deps
  # Check that depends on multiple packages
  # ---------------------------------------------------------------------------
  fixture-multi-check-deps = {
    packages = {
      server = {
        key = "srv000-server.drv";
        deps = [ "sys-go.drv" ];
      };
      client = {
        key = "cli000-client.drv";
        deps = [ "sys-go.drv" ];
      };
      shared = {
        key = "shr000-shared.drv";
        deps = [ "sys-go.drv" ];
      };
      default = {
        key = "srv000-server.drv";
        deps = [ "sys-go.drv" ];
      };
    };
    checks = {
      integration = {
        key = "int000-integration.drv";
        deps = [
          "srv000-server.drv"
          "cli000-client.drv"
          "shr000-shared.drv"
          "sys-go.drv"
        ];
      };
      unit-server = {
        key = "uts000-unit.drv";
        deps = [ "srv000-server.drv" "sys-go.drv" ];
      };
      unit-client = {
        key = "utc000-unit.drv";
        deps = [ "cli000-client.drv" "sys-go.drv" ];
      };
    };
    apps = { };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: devshell-deps
  # DevShell that depends on packages
  # ---------------------------------------------------------------------------
  fixture-devshell-deps = {
    packages = {
      mytool = {
        key = "tl000-mytool.drv";
        deps = [ "sys-rust.drv" ];
      };
      mylib = {
        key = "lb000-mylib.drv";
        deps = [ "sys-rust.drv" ];
      };
      default = {
        key = "tl000-mytool.drv";
        deps = [ "sys-rust.drv" ];
      };
    };
    checks = {
      test-mytool = {
        key = "tt000-test.drv";
        deps = [ "tl000-mytool.drv" "sys-rust.drv" ];
      };
    };
    apps = { };
    devShells = {
      default = {
        key = "ds000-devshell.drv";
        # DevShell includes both packages in its environment
        deps = [ "tl000-mytool.drv" "lb000-mylib.drv" "sys-rust.drv" ];
      };
    };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: app-via-package
  # App whose program points to a package that has its own deps
  # ---------------------------------------------------------------------------
  fixture-app-via-package = {
    packages = {
      utils = {
        key = "ut000-utils.drv";
        deps = [ "sys-coreutils.drv" ];
      };
      myapp = {
        key = "ma000-myapp.drv";
        deps = [ "ut000-utils.drv" "sys-coreutils.drv" ];
      };
      default = {
        key = "ma000-myapp.drv";
        deps = [ "ut000-utils.drv" "sys-coreutils.drv" ];
      };
    };
    checks = {
      # Check that depends on app (to test the app)
      test-app = {
        key = "ta000-test.drv";
        deps = [ "ma000-myapp.drv" "ut000-utils.drv" ];
      };
    };
    apps = {
      myapp = {
        key = "ma000-myapp.drv";
        deps = [ "ut000-utils.drv" "sys-coreutils.drv" ];
      };
      default = {
        key = "ma000-myapp.drv";
        deps = [ "ut000-utils.drv" "sys-coreutils.drv" ];
      };
    };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: check-independent-of-package
  # Check that shares no deps with any package (completely independent)
  # ---------------------------------------------------------------------------
  fixture-check-independent = {
    packages = {
      webserver = {
        key = "ws000-webserver.drv";
        deps = [ "sys-go.drv" ];
      };
      default = {
        key = "ws000-webserver.drv";
        deps = [ "sys-go.drv" ];
      };
    };
    checks = {
      # Linting check - doesn't depend on webserver at all
      lint = {
        key = "ln000-lint.drv";
        deps = [ "sys-golint.drv" ];
      };
      # Formatting check - also independent
      fmt = {
        key = "fm000-fmt.drv";
        deps = [ "sys-gofmt.drv" ];
      };
    };
    apps = { };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: check-depends-on-check
  # One check depends on another check's output
  # ---------------------------------------------------------------------------
  fixture-check-depends-on-check = {
    packages = {
      mylib = {
        key = "ml000-mylib.drv";
        deps = [ "sys-gcc.drv" ];
      };
      default = {
        key = "ml000-mylib.drv";
        deps = [ "sys-gcc.drv" ];
      };
    };
    checks = {
      # First check: builds test data
      build-test-data = {
        key = "btd00-build-test-data.drv";
        deps = [ "sys-python.drv" ];
      };
      # Second check: uses test data from first check
      integration = {
        key = "int00-integration.drv";
        deps =
          [ "btd00-build-test-data.drv" "ml000-mylib.drv" "sys-python.drv" ];
      };
      # Third check: depends on integration results
      report = {
        key = "rpt00-report.drv";
        deps = [ "int00-integration.drv" "sys-python.drv" ];
      };
    };
    apps = { };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: app-depends-on-check
  # App that depends on a check output (e.g., generated code from check)
  # ---------------------------------------------------------------------------
  fixture-app-depends-on-check = {
    packages = {
      codegen = {
        key = "cg000-codegen.drv";
        deps = [ "sys-haskell.drv" ];
      };
      default = {
        key = "cg000-codegen.drv";
        deps = [ "sys-haskell.drv" ];
      };
    };
    checks = {
      # Check that generates code as a side effect
      generate-api = {
        key = "ga000-generate-api.drv";
        deps = [ "cg000-codegen.drv" "sys-haskell.drv" ];
      };
    };
    apps = {
      # App that uses the generated API
      api-server = {
        key = "as000-api-server.drv";
        deps =
          [ "ga000-generate-api.drv" "cg000-codegen.drv" "sys-haskell.drv" ];
      };
      default = {
        key = "as000-api-server.drv";
        deps =
          [ "ga000-generate-api.drv" "cg000-codegen.drv" "sys-haskell.drv" ];
      };
    };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: devshell-depends-on-check
  # DevShell that includes a check output (e.g., generated tools)
  # ---------------------------------------------------------------------------
  fixture-devshell-depends-on-check = {
    packages = {
      compiler = {
        key = "cmp00-compiler.drv";
        deps = [ "sys-llvm.drv" ];
      };
      default = {
        key = "cmp00-compiler.drv";
        deps = [ "sys-llvm.drv" ];
      };
    };
    checks = {
      # Check that builds development tools
      build-dev-tools = {
        key = "bdt00-build-dev-tools.drv";
        deps = [ "cmp00-compiler.drv" "sys-llvm.drv" ];
      };
    };
    apps = { };
    devShells = {
      default = {
        key = "ds000-devshell.drv";
        deps =
          [ "bdt00-build-dev-tools.drv" "cmp00-compiler.drv" "sys-llvm.drv" ];
      };
    };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: app-depends-on-app
  # One app depends on another app (e.g., orchestrator calling worker)
  # ---------------------------------------------------------------------------
  fixture-app-depends-on-app = {
    packages = {
      worker = {
        key = "wrk00-worker.drv";
        deps = [ "sys-go.drv" ];
      };
      orchestrator = {
        key = "orc00-orchestrator.drv";
        deps = [ "wrk00-worker.drv" "sys-go.drv" ];
      };
      default = {
        key = "orc00-orchestrator.drv";
        deps = [ "wrk00-worker.drv" "sys-go.drv" ];
      };
    };
    checks = { };
    apps = {
      worker = {
        key = "wrk00-worker.drv";
        deps = [ "sys-go.drv" ];
      };
      orchestrator = {
        key = "orc00-orchestrator.drv";
        deps = [ "wrk00-worker.drv" "sys-go.drv" ];
      };
      default = {
        key = "orc00-orchestrator.drv";
        deps = [ "wrk00-worker.drv" "sys-go.drv" ];
      };
    };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: devshell-depends-on-app
  # DevShell that includes an app in its environment
  # ---------------------------------------------------------------------------
  fixture-devshell-depends-on-app = {
    packages = {
      cli-tool = {
        key = "cli00-cli-tool.drv";
        deps = [ "sys-rust.drv" ];
      };
      default = {
        key = "cli00-cli-tool.drv";
        deps = [ "sys-rust.drv" ];
      };
    };
    checks = { };
    apps = {
      cli = {
        key = "cli00-cli-tool.drv";
        deps = [ "sys-rust.drv" ];
      };
      default = {
        key = "cli00-cli-tool.drv";
        deps = [ "sys-rust.drv" ];
      };
    };
    devShells = {
      default = {
        key = "ds000-devshell.drv";
        # DevShell includes the CLI app
        deps = [ "cli00-cli-tool.drv" "sys-rust.drv" ];
      };
    };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: all-categories-interconnected
  # Complex fixture where all categories depend on each other
  # ---------------------------------------------------------------------------
  fixture-all-categories = {
    packages = {
      core = {
        key = "cor00-core.drv";
        deps = [ "sys-base.drv" ];
      };
      utils = {
        key = "utl00-utils.drv";
        deps = [ "cor00-core.drv" "sys-base.drv" ];
      };
      app-pkg = {
        key = "apk00-app.drv";
        deps = [ "utl00-utils.drv" "cor00-core.drv" "sys-base.drv" ];
      };
      default = {
        key = "apk00-app.drv";
        deps = [ "utl00-utils.drv" "cor00-core.drv" "sys-base.drv" ];
      };
    };
    checks = {
      test-core = {
        key = "tc000-test-core.drv";
        deps = [ "cor00-core.drv" "sys-base.drv" ];
      };
      test-utils = {
        key = "tu000-test-utils.drv";
        deps = [ "utl00-utils.drv" "cor00-core.drv" "sys-base.drv" ];
      };
      # Integration test depends on app package AND test-core check
      integration = {
        key = "int00-integration.drv";
        deps = [
          "apk00-app.drv"
          "tc000-test-core.drv"
          "utl00-utils.drv"
          "cor00-core.drv"
        ];
      };
    };
    apps = {
      myapp = {
        key = "apk00-app.drv";
        deps = [ "utl00-utils.drv" "cor00-core.drv" "sys-base.drv" ];
      };
      default = {
        key = "apk00-app.drv";
        deps = [ "utl00-utils.drv" "cor00-core.drv" "sys-base.drv" ];
      };
    };
    devShells = {
      default = {
        key = "ds000-devshell.drv";
        # DevShell depends on packages, checks output, and app
        deps = [
          "apk00-app.drv"
          "tc000-test-core.drv"
          "utl00-utils.drv"
          "cor00-core.drv"
        ];
      };
    };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: nixos-configuration
  # NixOS configuration that depends on packages
  # ---------------------------------------------------------------------------
  fixture-nixos-config = {
    packages = {
      myapp = {
        key = "app00-myapp.drv";
        deps = [ "sys-base.drv" ];
      };
      default = {
        key = "app00-myapp.drv";
        deps = [ "sys-base.drv" ];
      };
    };
    checks = { };
    apps = { };
    devShells = { };
    nixosConfigurations = {
      myserver = {
        key = "nixos00-myserver.drv";
        # NixOS config depends on the app package
        deps = [ "app00-myapp.drv" "sys-base.drv" "sys-nixos.drv" ];
      };
    };
    darwinConfigurations = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: darwin-configuration
  # Darwin configuration that depends on packages
  # ---------------------------------------------------------------------------
  fixture-darwin-config = {
    packages = {
      mytool = {
        key = "tool00-mytool.drv";
        deps = [ "sys-base.drv" ];
      };
      default = {
        key = "tool00-mytool.drv";
        deps = [ "sys-base.drv" ];
      };
    };
    checks = { };
    apps = { };
    devShells = { };
    nixosConfigurations = { };
    darwinConfigurations = {
      macbook = {
        key = "darwin00-macbook.drv";
        # Darwin config depends on the tool package
        deps = [ "tool00-mytool.drv" "sys-base.drv" "sys-darwin.drv" ];
      };
    };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: only-templates
  # Flake with ONLY templates, no packages/checks/apps/devShells
  # Edge case: should still generate valid CI config
  # ---------------------------------------------------------------------------
  fixture-only-templates = {
    packages = { };
    checks = { };
    apps = { };
    devShells = { };
    templates = {
      minimal = {
        key = "template-minimal";
        deps = [ ];
      };
      full = {
        key = "template-full";
        deps = [ ];
      };
    };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: only-devshells
  # Flake with ONLY devShells, no packages/checks/apps
  # Edge case: devShells with no package deps
  # ---------------------------------------------------------------------------
  fixture-only-devshells = {
    packages = { };
    checks = { };
    apps = { };
    devShells = {
      default = {
        key = "ds000-default.drv";
        deps = [ "sys-bash.drv" ];
      };
      ci = {
        key = "ds001-ci.drv";
        deps = [ "sys-bash.drv" ];
      };
    };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: only-apps
  # Flake with ONLY apps, no packages/checks/devShells
  # Edge case: apps that don't share derivations with packages
  # ---------------------------------------------------------------------------
  fixture-only-apps = {
    packages = { };
    checks = { };
    apps = {
      hello = {
        key = "app000-hello.drv";
        deps = [ "sys-bash.drv" ];
      };
      default = {
        key = "app000-hello.drv";
        deps = [ "sys-bash.drv" ];
      };
    };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: empty-flake
  # Completely empty flake - no outputs at all
  # Edge case: should not crash, should produce minimal valid CI
  # ---------------------------------------------------------------------------
  fixture-empty = {
    packages = { };
    checks = { };
    apps = { };
    devShells = { };
  };

  # ---------------------------------------------------------------------------
  # FIXTURE: apps-default-differs
  # apps.default points to different derivation than apps.myapp
  # Edge case: both should get separate jobs
  # ---------------------------------------------------------------------------
  fixture-apps-default-differs = {
    packages = { };
    checks = { };
    apps = {
      myapp = {
        key = "app000-myapp.drv";
        deps = [ "sys-rust.drv" ];
      };
      default = {
        key = "app001-other.drv";  # Different drv!
        deps = [ "sys-go.drv" ];
      };
    };
    devShells = { };
  };

  # Run a local fixture test with expected assertions
  runFixtureTest = { name, fixture, assertions }:
    let
      results = map (a:
        let
          matched = matchDeps {
            result = fixture;
            category = a.category;
            jobName = a.jobName;
          };
          pass = a.check matched;
        in {
          assertionName = a.name;
          inherit pass matched;
          expected = a.expected or "see check function";
        }) assertions;
      failures = builtins.filter (r: !r.pass) results;
    in {
      success = failures == [ ];
      message = if failures == [ ] then
        "${name}: PASS (${toString (builtins.length assertions)} assertions)"
      else
        ''
          ${name}: FAIL
        '' + lib.concatMapStringsSep "\n" (f:
          "  - ${f.assertionName}: got ${
              builtins.toJSON f.matched
            }, expected ${f.expected}") failures;
    };

  # ============================================================================
  # LOCAL TEST DEFINITIONS
  # ============================================================================

  localTests = [
    # --- Basic tests ---
    (runFixtureTest {
      name = "minimal";
      fixture = fixture-minimal;
      assertions = [{
        name = "package has no check deps";
        category = "packages";
        jobName = "hello";
        check = matched: !(lib.any (lib.hasPrefix "checks:") matched);
        expected = "no checks:* in needs";
      }];
    })

    (runFixtureTest {
      name = "shared-drv-name";
      fixture = fixture-shared-drv-name;
      assertions = [
        {
          name = "package does NOT depend on check with same name";
          category = "packages";
          jobName = "myapp";
          check = matched: !(builtins.elem "checks:myapp" matched);
          expected = "checks:myapp NOT in needs";
        }
        {
          name = "check depends on package (same key in deps)";
          category = "checks";
          jobName = "myapp";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
      ];
    })

    (runFixtureTest {
      name = "package-alias";
      fixture = fixture-package-alias;
      assertions = [{
        name = "check depends on packages:default (not named alias)";
        category = "checks";
        jobName = "test-mylib";
        check = matched:
          builtins.elem "packages:default" matched
          && !(builtins.elem "packages:mylib" matched);
        expected = "packages:default in needs, packages:mylib NOT in needs";
      }];
    })

    # --- Nested chain tests ---
    (runFixtureTest {
      name = "nested-chain";
      fixture = fixture-nested-chain;
      assertions = [
        {
          name = "pkgA depends on pkgB";
          category = "packages";
          jobName = "pkgA";
          check = matched: builtins.elem "packages:pkgB" matched;
          expected = "packages:pkgB in needs";
        }
        {
          name = "pkgA does NOT directly list pkgC (only via transitive)";
          category = "packages";
          jobName = "pkgA";
          # pkgA's direct deps don't include pkgC's key, only pkgB
          check = matched: !(builtins.elem "packages:pkgC" matched);
          expected = "packages:pkgC NOT in direct needs (transitive only)";
        }
        {
          name = "pkgB depends on pkgC";
          category = "packages";
          jobName = "pkgB";
          check = matched: builtins.elem "packages:pkgC" matched;
          expected = "packages:pkgC in needs";
        }
        {
          name = "pkgC depends on pkgD";
          category = "packages";
          jobName = "pkgC";
          check = matched: builtins.elem "packages:pkgD" matched;
          expected = "packages:pkgD in needs";
        }
        {
          name = "check depends on all packages in chain";
          category = "checks";
          jobName = "test-chain";
          check = matched:
            builtins.elem "packages:default" matched
            && builtins.elem "packages:pkgB" matched
            && builtins.elem "packages:pkgC" matched
            && builtins.elem "packages:pkgD" matched;
          expected = "all chain packages in needs";
        }
        {
          name = "app depends on pkgB (direct dep of pkgA)";
          category = "apps";
          jobName = "myapp";
          check = matched: builtins.elem "packages:pkgB" matched;
          expected = "packages:pkgB in needs";
        }
      ];
    })

    # --- Diamond dependency tests ---
    (runFixtureTest {
      name = "diamond-deps";
      fixture = fixture-diamond-deps;
      assertions = [
        {
          name = "pkgA depends on both pkgB and pkgC";
          category = "packages";
          jobName = "pkgA";
          check = matched:
            builtins.elem "packages:pkgB" matched
            && builtins.elem "packages:pkgC" matched;
          expected = "packages:pkgB and packages:pkgC in needs";
        }
        {
          name = "pkgA depends on pkgD (shared by B and C)";
          category = "packages";
          jobName = "pkgA";
          check = matched: builtins.elem "packages:pkgD" matched;
          expected = "packages:pkgD in needs";
        }
        {
          name = "pkgB depends on pkgD";
          category = "packages";
          jobName = "pkgB";
          check = matched: builtins.elem "packages:pkgD" matched;
          expected = "packages:pkgD in needs";
        }
        {
          name = "pkgC depends on pkgD";
          category = "packages";
          jobName = "pkgC";
          check = matched: builtins.elem "packages:pkgD" matched;
          expected = "packages:pkgD in needs";
        }
        {
          name = "check depends on entire diamond";
          category = "checks";
          jobName = "test-diamond";
          check = matched:
            builtins.elem "packages:default" matched
            && builtins.elem "packages:pkgB" matched
            && builtins.elem "packages:pkgC" matched
            && builtins.elem "packages:pkgD" matched;
          expected = "all diamond packages in needs";
        }
      ];
    })

    # --- buildInputs tests ---
    (runFixtureTest {
      name = "build-inputs";
      fixture = fixture-build-inputs;
      assertions = [
        {
          name = "myapp depends on libfoo (via buildInputs)";
          category = "packages";
          jobName = "myapp";
          check = matched: builtins.elem "packages:libfoo" matched;
          expected = "packages:libfoo in needs";
        }
        {
          name = "check depends on both myapp and libfoo";
          category = "checks";
          jobName = "test-myapp";
          check = matched:
            builtins.elem "packages:default" matched
            && builtins.elem "packages:libfoo" matched;
          expected = "packages:default and packages:libfoo in needs";
        }
      ];
    })

    # --- String interpolation tests ---
    (runFixtureTest {
      name = "string-interpolation";
      fixture = fixture-string-interpolation;
      assertions = [
        {
          name = "wrapper depends on helper (via \${helper}/bin/...)";
          category = "packages";
          jobName = "wrapper";
          check = matched: builtins.elem "packages:helper" matched;
          expected = "packages:helper in needs";
        }
        {
          name = "app depends on helper (transitively via wrapper)";
          category = "apps";
          jobName = "wrapper";
          check = matched: builtins.elem "packages:helper" matched;
          expected = "packages:helper in needs";
        }
      ];
    })

    # --- Multi-check deps tests ---
    (runFixtureTest {
      name = "multi-check-deps";
      fixture = fixture-multi-check-deps;
      assertions = [
        {
          name = "integration check depends on server, client, shared";
          category = "checks";
          jobName = "integration";
          check = matched:
            builtins.elem "packages:default" matched && # server = default
            builtins.elem "packages:client" matched
            && builtins.elem "packages:shared" matched;
          expected = "all three packages in needs";
        }
        {
          name = "unit-server check depends only on server";
          category = "checks";
          jobName = "unit-server";
          check = matched:
            builtins.elem "packages:default" matched
            && !(builtins.elem "packages:client" matched)
            && !(builtins.elem "packages:shared" matched);
          expected = "only packages:default in needs";
        }
        {
          name = "unit-client check depends only on client";
          category = "checks";
          jobName = "unit-client";
          check = matched:
            builtins.elem "packages:client" matched
            && !(builtins.elem "packages:default" matched)
            && !(builtins.elem "packages:shared" matched);
          expected = "only packages:client in needs";
        }
      ];
    })

    # --- DevShell tests ---
    (runFixtureTest {
      name = "devshell-deps";
      fixture = fixture-devshell-deps;
      assertions = [
        {
          name = "devShell depends on mytool";
          category = "devShells";
          jobName = "default";
          check = matched:
            builtins.elem "packages:default" matched; # mytool = default
          expected = "packages:default in needs";
        }
        {
          name = "devShell depends on mylib";
          category = "devShells";
          jobName = "default";
          check = matched: builtins.elem "packages:mylib" matched;
          expected = "packages:mylib in needs";
        }
      ];
    })

    # --- App via package tests ---
    (runFixtureTest {
      name = "app-via-package";
      fixture = fixture-app-via-package;
      assertions = [
        {
          name = "app depends on utils (transitive via myapp package)";
          category = "apps";
          jobName = "myapp";
          check = matched: builtins.elem "packages:utils" matched;
          expected = "packages:utils in needs";
        }
        {
          name = "check depends on myapp and utils";
          category = "checks";
          jobName = "test-app";
          check = matched:
            builtins.elem "packages:default" matched
            && builtins.elem "packages:utils" matched;
          expected = "packages:default and packages:utils in needs";
        }
      ];
    })

    # --- Independent check tests ---
    (runFixtureTest {
      name = "check-independent";
      fixture = fixture-check-independent;
      assertions = [
        {
          name = "lint check has no package deps";
          category = "checks";
          jobName = "lint";
          check = matched: !(lib.any (lib.hasPrefix "packages:") matched);
          expected = "no packages:* in needs";
        }
        {
          name = "fmt check has no package deps";
          category = "checks";
          jobName = "fmt";
          check = matched: !(lib.any (lib.hasPrefix "packages:") matched);
          expected = "no packages:* in needs";
        }
        {
          name = "webserver has no check deps";
          category = "packages";
          jobName = "webserver";
          check = matched: !(lib.any (lib.hasPrefix "checks:") matched);
          expected = "no checks:* in needs";
        }
      ];
    })

    # --- Check depends on check tests ---
    (runFixtureTest {
      name = "check-depends-on-check";
      fixture = fixture-check-depends-on-check;
      assertions = [
        {
          name = "integration check depends on build-test-data check";
          category = "checks";
          jobName = "integration";
          check = matched: builtins.elem "checks:build-test-data" matched;
          expected = "checks:build-test-data in needs";
        }
        {
          name = "integration check also depends on package";
          category = "checks";
          jobName = "integration";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
        {
          name = "report check depends on integration check";
          category = "checks";
          jobName = "report";
          check = matched: builtins.elem "checks:integration" matched;
          expected = "checks:integration in needs";
        }
        {
          name = "build-test-data has no check deps (it's the root)";
          category = "checks";
          jobName = "build-test-data";
          check = matched: !(lib.any (lib.hasPrefix "checks:") matched);
          expected = "no checks:* in needs";
        }
      ];
    })

    # --- App depends on check tests ---
    (runFixtureTest {
      name = "app-depends-on-check";
      fixture = fixture-app-depends-on-check;
      assertions = [
        {
          name = "api-server app depends on generate-api check";
          category = "apps";
          jobName = "api-server";
          check = matched: builtins.elem "checks:generate-api" matched;
          expected = "checks:generate-api in needs";
        }
        {
          name = "api-server app also depends on codegen package";
          category = "apps";
          jobName = "api-server";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
      ];
    })

    # --- DevShell depends on check tests ---
    (runFixtureTest {
      name = "devshell-depends-on-check";
      fixture = fixture-devshell-depends-on-check;
      assertions = [
        {
          name = "devShell depends on build-dev-tools check";
          category = "devShells";
          jobName = "default";
          check = matched: builtins.elem "checks:build-dev-tools" matched;
          expected = "checks:build-dev-tools in needs";
        }
        {
          name = "devShell also depends on compiler package";
          category = "devShells";
          jobName = "default";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
      ];
    })

    # --- App depends on app tests ---
    (runFixtureTest {
      name = "app-depends-on-app";
      fixture = fixture-app-depends-on-app;
      assertions = [
        {
          name = "orchestrator app depends on worker package";
          category = "apps";
          jobName = "orchestrator";
          check = matched: builtins.elem "packages:worker" matched;
          expected = "packages:worker in needs";
        }
        {
          name = "worker app has no app deps";
          category = "apps";
          jobName = "worker";
          check = matched: !(lib.any (lib.hasPrefix "apps:") matched);
          expected = "no apps:* in needs";
        }
      ];
    })

    # --- DevShell depends on app tests ---
    (runFixtureTest {
      name = "devshell-depends-on-app";
      fixture = fixture-devshell-depends-on-app;
      assertions = [{
        name = "devShell depends on cli-tool (via package key)";
        category = "devShells";
        jobName = "default";
        # Note: packages:default wins over apps:cli since packages have higher priority
        check = matched: builtins.elem "packages:default" matched;
        expected =
          "packages:default in needs (package wins over app for same key)";
      }];
    })

    # --- All categories interconnected tests ---
    (runFixtureTest {
      name = "all-categories-interconnected";
      fixture = fixture-all-categories;
      assertions = [
        {
          name = "integration check depends on test-core check";
          category = "checks";
          jobName = "integration";
          check = matched: builtins.elem "checks:test-core" matched;
          expected = "checks:test-core in needs";
        }
        {
          name = "integration check depends on app package";
          category = "checks";
          jobName = "integration";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
        {
          name = "integration check depends on utils";
          category = "checks";
          jobName = "integration";
          check = matched: builtins.elem "packages:utils" matched;
          expected = "packages:utils in needs";
        }
        {
          name = "devShell depends on test-core check";
          category = "devShells";
          jobName = "default";
          check = matched: builtins.elem "checks:test-core" matched;
          expected = "checks:test-core in needs";
        }
        {
          name = "devShell depends on app package (default)";
          category = "devShells";
          jobName = "default";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
        {
          name = "devShell depends on utils package";
          category = "devShells";
          jobName = "default";
          check = matched: builtins.elem "packages:utils" matched;
          expected = "packages:utils in needs";
        }
        {
          name = "app depends on utils and core packages";
          category = "apps";
          jobName = "myapp";
          check = matched:
            builtins.elem "packages:utils" matched
            && builtins.elem "packages:core" matched;
          expected = "packages:utils and packages:core in needs";
        }
        {
          name = "utils package depends on core package";
          category = "packages";
          jobName = "utils";
          check = matched: builtins.elem "packages:core" matched;
          expected = "packages:core in needs";
        }
      ];
    })

    # --- NixOS configuration tests ---
    (runFixtureTest {
      name = "nixos-config";
      fixture = fixture-nixos-config;
      assertions = [
        {
          name = "nixosConfiguration depends on package";
          category = "nixosConfigurations";
          jobName = "myserver";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
        {
          name = "package does not depend on nixosConfiguration";
          category = "packages";
          jobName = "myapp";
          check = matched:
            !(lib.any (lib.hasPrefix "nixosConfigurations:") matched);
          expected = "no nixosConfigurations:* in needs";
        }
      ];
    })

    # --- Darwin configuration tests ---
    (runFixtureTest {
      name = "darwin-config";
      fixture = fixture-darwin-config;
      assertions = [
        {
          name = "darwinConfiguration depends on package";
          category = "darwinConfigurations";
          jobName = "macbook";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
        {
          name = "package does not depend on darwinConfiguration";
          category = "packages";
          jobName = "mytool";
          check = matched:
            !(lib.any (lib.hasPrefix "darwinConfigurations:") matched);
          expected = "no darwinConfigurations:* in needs";
        }
      ];
    })

    # --- Empty/Edge flake tests ---
    (runFixtureTest {
      name = "only-templates";
      fixture = fixture-only-templates;
      assertions = [
        {
          name = "templates have no needs (empty deps)";
          category = "templates";
          jobName = "minimal";
          check = matched: matched == [ ];
          expected = "empty needs list";
        }
        {
          name = "full template also has no needs";
          category = "templates";
          jobName = "full";
          check = matched: matched == [ ];
          expected = "empty needs list";
        }
      ];
    })

    (runFixtureTest {
      name = "only-devshells";
      fixture = fixture-only-devshells;
      assertions = [
        {
          name = "devShell has no package deps (none exist)";
          category = "devShells";
          jobName = "default";
          check = matched: !(lib.any (lib.hasPrefix "packages:") matched);
          expected = "no packages:* in needs";
        }
        {
          name = "ci devShell has no package deps";
          category = "devShells";
          jobName = "ci";
          check = matched: !(lib.any (lib.hasPrefix "packages:") matched);
          expected = "no packages:* in needs";
        }
      ];
    })

    (runFixtureTest {
      name = "only-apps";
      fixture = fixture-only-apps;
      assertions = [
        {
          name = "app has no package deps (none exist)";
          category = "apps";
          jobName = "hello";
          check = matched: !(lib.any (lib.hasPrefix "packages:") matched);
          expected = "no packages:* in needs";
        }
        {
          name = "apps:default also has no package deps";
          category = "apps";
          jobName = "default";
          check = matched: !(lib.any (lib.hasPrefix "packages:") matched);
          expected = "no packages:* in needs";
        }
      ];
    })

    (runFixtureTest {
      name = "empty-flake";
      fixture = fixture-empty;
      assertions = [{
        # This is a degenerate case - no jobs to test
        # We just verify matchDeps doesn't crash on empty fixture
        name = "empty fixture doesn't crash matchDeps";
        category = "packages";
        jobName = "nonexistent";
        check = matched: matched == [ ];  # No matches for nonexistent job
        expected = "empty needs list (no jobs exist)";
      }];
    })

    (runFixtureTest {
      name = "apps-default-differs";
      fixture = fixture-apps-default-differs;
      assertions = [
        {
          name = "apps:myapp has no deps on apps:default (different drvs)";
          category = "apps";
          jobName = "myapp";
          check = matched: !(builtins.elem "apps:default" matched);
          expected = "apps:default NOT in needs";
        }
        {
          name = "apps:default has no deps on apps:myapp (different drvs)";
          category = "apps";
          jobName = "default";
          check = matched: !(builtins.elem "apps:myapp" matched);
          expected = "apps:myapp NOT in needs";
        }
      ];
    })
  ];

  # ============================================================================
  # GENERATOR TESTS
  # Tests for gitlab-ci-generator.nix functionality
  # ============================================================================

  # Import the generator for testing
  generator = import ../gitlab-ci-generator.nix;

  # Minimal attrmap for testing
  minimalAttrMap = builtins.toJSON {
    attrMap = { "packages:hello" = "abc123-hello.drv"; };
    pkgDrvs = { "abc123-hello.drv" = "packages:hello"; };
    deps = { "packages:hello" = [ ]; };
  };

  generatorTestsList = [
    # Test 1: null gitlabConfig produces valid output
    (let
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = minimalAttrMap;
        gitlabConfig = null;
      };
    in {
      name = "generator:empty-gitlab-config";
      success = result ? stages && result ? "packages:hello";
      message = if result ? stages && result ? "packages:hello" then
        "generator:empty-gitlab-config: PASS"
      else
        "generator:empty-gitlab-config: FAIL - missing expected keys";
    })

    # Test 2: Custom stages via overlay
    (let
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = minimalAttrMap;
        gitlabConfig = prev: prev // {
          stages = [ "build" "test" "validate" "deploy" ];
        };
      };
    in {
      name = "generator:custom-stages";
      success = result.stages == [ "build" "test" "validate" "deploy" ];
      message = if result.stages == [ "build" "test" "validate" "deploy" ] then
        "generator:custom-stages: PASS"
      else
        "generator:custom-stages: FAIL - stages = ${
          builtins.toJSON result.stages
        }";
    })

    # Test 3: Custom jobs are added via overlay
    (let
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = minimalAttrMap;
        gitlabConfig = prev: prev // {
          deploy-staging = {
            stage = "deploy";
            script = [ "nix run .#staging" ];
          };
        };
      };
    in {
      name = "generator:custom-jobs";
      success = result ? deploy-staging && result.deploy-staging.stage
        == "deploy";
      message = if result ? deploy-staging && result.deploy-staging.stage
      == "deploy" then
        "generator:custom-jobs: PASS"
      else
        "generator:custom-jobs: FAIL - deploy-staging not found or wrong";
    })

    # Test 4: Complex gitlab config with rules via overlay
    (let
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = minimalAttrMap;
        gitlabConfig = prev: prev // {
          stages = [ "build" "test" "validate" "deploy" ];
          deploy-staging = {
            stage = "deploy";
            script = [ "nix run .#staging -L" ];
            rules = [{ "if" = ''$CI_COMMIT_BRANCH == "staging"''; }];
          };
          deploy-prod = {
            stage = "deploy";
            script = [ "nix run .#prod -L" ];
            rules = [{ "if" = ''$CI_COMMIT_BRANCH == "prod"''; }];
          };
        };
      };
    in {
      name = "generator:forme-style-config";
      success = result ? deploy-staging && result ? deploy-prod
        && result.deploy-staging ? rules
        && builtins.length result.deploy-staging.rules == 1
        && result.deploy-staging.rules
        == [{ "if" = ''$CI_COMMIT_BRANCH == "staging"''; }];
      message = if result ? deploy-staging && result ? deploy-prod
      && result.deploy-staging ? rules && result.deploy-staging.rules
      == [{ "if" = ''$CI_COMMIT_BRANCH == "staging"''; }] then
        "generator:forme-style-config: PASS"
      else
        "generator:forme-style-config: FAIL - got ${
          builtins.toJSON (result.deploy-staging or "missing")
        }";
    })

    # Test 5: Nested quotes in config are preserved via overlay
    (let
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = minimalAttrMap;
        gitlabConfig = prev: prev // {
          my-job = {
            script = [ ''echo "hello \"world\""'' "test with 'quotes'" ];
          };
        };
      };
    in {
      name = "generator:nested-quotes";
      success = result ? my-job && builtins.length result.my-job.script == 2;
      message =
        if result ? my-job && builtins.length result.my-job.script == 2 then
          "generator:nested-quotes: PASS"
        else
          "generator:nested-quotes: FAIL";
    })

    # Test 6: nixosConfigurations generates correct build command
    (let
      nixosAttrMap = builtins.toJSON {
        attrMap = {
          "nixosConfigurations:myserver" = "abc123-nixos-system.drv";
        };
        pkgDrvs = { };
        deps = { "nixosConfigurations:myserver" = [ ]; };
      };
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = nixosAttrMap;
        gitlabConfig = null;
      };
    in {
      name = "generator:nixos-config-build-command";
      success = result ? "nixosConfigurations:myserver"
        && builtins.length result."nixosConfigurations:myserver".script == 1
        && result."nixosConfigurations:myserver".script
        == [ "nixos-rebuild build --flake .#myserver -L" ];
      message = if result ? "nixosConfigurations:myserver"
      && result."nixosConfigurations:myserver".script
      == [ "nixos-rebuild build --flake .#myserver -L" ] then
        "generator:nixos-config-build-command: PASS"
      else
        "generator:nixos-config-build-command: FAIL - got ${
          builtins.toJSON
          (result."nixosConfigurations:myserver".script or "missing")
        }";
    })

    # Test 7: darwinConfigurations generates correct build command
    (let
      darwinAttrMap = builtins.toJSON {
        attrMap = {
          "darwinConfigurations:macbook" = "xyz789-darwin-system.drv";
        };
        pkgDrvs = { };
        deps = { "darwinConfigurations:macbook" = [ ]; };
      };
      result = generator {
        inherit lib;
        system = "aarch64-darwin";
        attrMapJson = darwinAttrMap;
        gitlabConfig = null;
      };
    in {
      name = "generator:darwin-config-build-command";
      success = result ? "darwinConfigurations:macbook"
        && builtins.length result."darwinConfigurations:macbook".script == 1
        && result."darwinConfigurations:macbook".script
        == [ "darwin-rebuild build --flake .#macbook -L" ];
      message = if result ? "darwinConfigurations:macbook"
      && result."darwinConfigurations:macbook".script
      == [ "darwin-rebuild build --flake .#macbook -L" ] then
        "generator:darwin-config-build-command: PASS"
      else
        "generator:darwin-config-build-command: FAIL - got ${
          builtins.toJSON
          (result."darwinConfigurations:macbook".script or "missing")
        }";
    })

    # Test 8: nixosConfigurations has build stage
    (let
      nixosAttrMap = builtins.toJSON {
        attrMap = {
          "nixosConfigurations:myserver" = "abc123-nixos-system.drv";
        };
        pkgDrvs = { };
        deps = { "nixosConfigurations:myserver" = [ ]; };
      };
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = nixosAttrMap;
        gitlabConfig = null;
      };
    in {
      name = "generator:nixos-config-stage";
      success = result."nixosConfigurations:myserver".stage == "build";
      message = if result."nixosConfigurations:myserver".stage == "build" then
        "generator:nixos-config-stage: PASS"
      else
        "generator:nixos-config-stage: FAIL - got ${
          result."nixosConfigurations:myserver".stage or "missing"
        }";
    })

    # Test 9: templates generate correct check command
    (let
      templatesAttrMap = builtins.toJSON {
        attrMap = { "templates:minimal" = "template-minimal"; };
        pkgDrvs = { };
        deps = { "templates:minimal" = [ ]; };
      };
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = templatesAttrMap;
        gitlabConfig = null;
      };
    in {
      name = "generator:templates-check-command";
      success = result ? "templates:minimal"
        && builtins.length result."templates:minimal".script == 1
        && result."templates:minimal".script
        == [ ''test -d "$(nix eval --raw .#templates.minimal.path)"'' ];
      message = if result ? "templates:minimal"
      && result."templates:minimal".script
      == [ ''test -d "$(nix eval --raw .#templates.minimal.path)"'' ] then
        "generator:templates-check-command: PASS"
      else
        "generator:templates-check-command: FAIL - got ${
          builtins.toJSON (result."templates:minimal".script or "missing")
        }";
    })

    # Test 10: templates have validate stage
    (let
      templatesAttrMap = builtins.toJSON {
        attrMap = { "templates:minimal" = "template-minimal"; };
        pkgDrvs = { };
        deps = { "templates:minimal" = [ ]; };
      };
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = templatesAttrMap;
        gitlabConfig = null;
      };
    in {
      name = "generator:templates-stage";
      success = result."templates:minimal".stage == "validate";
      message = if result."templates:minimal".stage == "validate" then
        "generator:templates-stage: PASS"
      else
        "generator:templates-stage: FAIL - got ${
          result."templates:minimal".stage or "missing"
        }";
    })

    # Test 11: templates have empty needs
    (let
      templatesAttrMap = builtins.toJSON {
        attrMap = { "templates:minimal" = "template-minimal"; };
        pkgDrvs = { };
        deps = { "templates:minimal" = [ ]; };
      };
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = templatesAttrMap;
        gitlabConfig = null;
      };
    in {
      name = "generator:templates-needs-empty";
      success = result."templates:minimal".needs == [ ];
      message = if result."templates:minimal".needs == [ ] then
        "generator:templates-needs-empty: PASS"
      else
        "generator:templates-needs-empty: FAIL - got ${
          builtins.toJSON result."templates:minimal".needs
        }";
    })

    # Test 12: overlay modifies generated job's needs
    (let
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = minimalAttrMap;
        gitlabConfig = prev: prev // {
          "packages:hello" = prev."packages:hello" // {
            needs = prev."packages:hello".needs ++ [ "custom-job" ];
          };
        };
      };
    in {
      name = "generator:overlay-modify-needs";
      success = builtins.elem "custom-job" result."packages:hello".needs;
      message = if builtins.elem "custom-job" result."packages:hello".needs then
        "generator:overlay-modify-needs: PASS"
      else
        "generator:overlay-modify-needs: FAIL - got ${builtins.toJSON result."packages:hello".needs}";
    })

    # Test 13: overlay extends variables
    (let
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = minimalAttrMap;
        gitlabConfig = prev: prev // {
          variables = prev.variables // { CUSTOM = "value"; };
        };
      };
    in {
      name = "generator:overlay-extend-variables";
      success = result.variables ? CUSTOM && result.variables ? NIX_CONFIG;
      message = if result.variables ? CUSTOM && result.variables ? NIX_CONFIG then
        "generator:overlay-extend-variables: PASS"
      else
        "generator:overlay-extend-variables: FAIL";
    })

    # Test 14: overlay receives all generated jobs
    (let
      multiAttrMap = builtins.toJSON {
        attrMap = {
          "packages:hello" = "abc123-hello.drv";
          "checks:test" = "def456-test.drv";
        };
        pkgDrvs = { };
        deps = {
          "packages:hello" = [ ];
          "checks:test" = [ "abc123-hello.drv" ];
        };
      };
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = multiAttrMap;
        gitlabConfig = prev:
          assert prev ? "packages:hello";
          assert prev ? "checks:test";
          assert prev ? "flake:show";
          assert prev ? "flake:check";
          prev;
      };
    in {
      name = "generator:overlay-receives-all";
      success = result ? "packages:hello" && result ? "checks:test";
      message = if result ? "packages:hello" && result ? "checks:test" then
        "generator:overlay-receives-all: PASS"
      else
        "generator:overlay-receives-all: FAIL";
    })

    # Test 15: attrset gitlabConfig merges on top of generated config
    (let
      result = generator {
        inherit lib;
        system = "x86_64-linux";
        attrMapJson = minimalAttrMap;
        gitlabConfig = {
          stages = [ "build" "test" "validate" "deploy" ];
          deploy-prod = {
            stage = "deploy";
            script = [ "nix run .#prod -L" ];
          };
          deploy-staging = {
            stage = "deploy";
            script = [ "nix run .#staging -L" ];
          };
        };
      };
    in {
      name = "generator:attrset-gitlab-config";
      success = result ? deploy-prod && result ? deploy-staging
        && result ? "packages:hello" && result ? "flake:show"
        && result.stages == [ "build" "test" "validate" "deploy" ]
        && result.deploy-prod.stage == "deploy";
      message = if result ? deploy-prod && result ? deploy-staging
        && result ? "packages:hello" && result ? "flake:show"
        && result.stages == [ "build" "test" "validate" "deploy" ]
        && result.deploy-prod.stage == "deploy" then
        "generator:attrset-gitlab-config: PASS"
      else
        "generator:attrset-gitlab-config: FAIL - got ${builtins.toJSON (builtins.attrNames result)}";
    })
  ];

  scriptTestsList = [
    # Test that the generated script uses realpath for FLAKE_URL
    (let
      scriptSource = builtins.readFile ../gitlab-ci.nix;
    in {
      name = "script:uses-realpath";
      success = lib.hasInfix "realpath" scriptSource;
      message = if lib.hasInfix "realpath" scriptSource then
        "script:uses-realpath: PASS"
      else
        "script:uses-realpath: FAIL - gitlab-ci.nix does not contain realpath";
    })
  ];


  generatorTests = let
    allTests = generatorTestsList ++ scriptTestsList;
    failures = builtins.filter (t: !t.success) allTests;
    passes = builtins.filter (t: t.success) allTests;
  in {
    passed = builtins.length passes;
    failed = builtins.length failures;
    total = builtins.length allTests;
    results = allTests;
    summary = lib.concatStringsSep "
" (map (t: t.message) allTests)
      + "

" + "Results: ${toString (builtins.length passes)}/${
        toString (builtins.length allTests)
      } passed";
  };

  # ============================================================================
  # INTEGRATION TESTS
  # Evaluate real flake fixtures end-to-end: drv key extraction + transitive
  # dep computation (via .drv reading, simulating nix-store -qR) + matching
  # ============================================================================

  fixturesDir = ./fixtures;

  # Structural invariant: packages must NEVER depend on checks.
  # A package that needs a check is always a bug — the dependency should
  # flow the other direction (checks depend on packages, not vice versa).
  mkPackagesDontNeedChecks = result:
    lib.concatMap (pkgName:
      [{
        name = "INVARIANT: packages:${pkgName} never needs any check";
        category = "packages";
        jobName = pkgName;
        check = matched: !(lib.any (lib.hasPrefix "checks:") matched);
        expected = "no checks:* in needs";
      }]
    ) (builtins.attrNames (result.packages or { }));

  runIntegrationTest = { name, fixtureName, assertions }:
    let
      result = testFlake fixtureName;

      # Auto-generate invariant assertions for this fixture
      invariantAssertions = mkPackagesDontNeedChecks result;
      allAssertions = assertions ++ invariantAssertions;

      testResults = map (a:
        let
          matched = matchDeps {
            inherit result;
            category = a.category;
            jobName = a.jobName;
          };
          pass = a.check matched;
        in {
          assertionName = a.name;
          inherit pass matched;
          expected = a.expected or "see check function";
        }) allAssertions;
      failures = builtins.filter (r: !r.pass) testResults;
    in {
      success = failures == [ ];
      message = if failures == [ ] then
        "${name}: PASS (${toString (builtins.length allAssertions)} assertions)"
      else
        ''
          ${name}: FAIL
        '' + lib.concatMapStringsSep "\n" (f:
          "  - ${f.assertionName}: got ${
              builtins.toJSON f.matched
            }, expected ${f.expected}") failures;
    };

  integrationTests = [
    (runIntegrationTest {
      name = "integration:chain";
      fixtureName = "chain";
      assertions = [
        {
          name = "pkgA depends on pkgB";
          category = "packages";
          jobName = "pkgA";
          check = matched: builtins.elem "packages:pkgB" matched;
          expected = "packages:pkgB in needs";
        }
        {
          name = "pkgB depends on pkgC";
          category = "packages";
          jobName = "pkgB";
          check = matched: builtins.elem "packages:pkgC" matched;
          expected = "packages:pkgC in needs";
        }
        {
          name = "pkgC has no package deps";
          category = "packages";
          jobName = "pkgC";
          check = matched: !(lib.any (lib.hasPrefix "packages:") matched);
          expected = "no packages:* in needs";
        }
        {
          name = "check depends on pkgA (via default)";
          category = "checks";
          jobName = "test-chain";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
        {
          name = "app depends on pkgB and pkgC";
          category = "apps";
          jobName = "myapp";
          check = matched:
            builtins.elem "packages:pkgB" matched
            && builtins.elem "packages:pkgC" matched;
          expected = "packages:pkgB and pkgC in needs";
        }
      ];
    })

    (runIntegrationTest {
      name = "integration:check-chain";
      fixtureName = "check-chain";
      assertions = [
        {
          name = "integration check depends on gen-test-data check";
          category = "checks";
          jobName = "integration";
          check = matched: builtins.elem "checks:gen-test-data" matched;
          expected = "checks:gen-test-data in needs";
        }
        {
          name = "gen-test-data has no check deps";
          category = "checks";
          jobName = "gen-test-data";
          check = matched: !(lib.any (lib.hasPrefix "checks:") matched);
          expected = "no checks:* in needs";
        }
        {
          name = "unit check depends on package";
          category = "checks";
          jobName = "unit";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
      ];
    })

    (runIntegrationTest {
      name = "integration:shared-name";
      fixtureName = "shared-name";
      assertions = [
        {
          name =
            "packages:myapp does NOT depend on checks:myapp (different hashes!)";
          category = "packages";
          jobName = "myapp";
          check = matched: !(builtins.elem "checks:myapp" matched);
          expected = "checks:myapp NOT in needs";
        }
        {
          name =
            "checks:myapp does NOT depend on packages:myapp (different hashes!)";
          category = "checks";
          jobName = "myapp";
          check = matched:
            !(builtins.elem "packages:myapp" matched)
            && !(builtins.elem "packages:default" matched);
          expected = "no package deps in needs";
        }
        {
          name = "checks:test-pkg depends on packages:default";
          category = "checks";
          jobName = "test-pkg";
          check = matched: builtins.elem "packages:default" matched;
          expected = "packages:default in needs";
        }
      ];
    })

    (runIntegrationTest {
      name = "integration:minimal";
      fixtureName = "minimal";
      assertions = [
        {
          name = "package has no check deps";
          category = "packages";
          jobName = "hello";
          check = matched: !(lib.any (lib.hasPrefix "checks:") matched);
          expected = "no checks:* in needs";
        }
        {
          name = "check has no package deps";
          category = "checks";
          jobName = "test-hello";
          check = matched: !(lib.any (lib.hasPrefix "packages:") matched);
          expected = "no packages:* in needs";
        }
      ];
    })

    (runIntegrationTest {
      name = "integration:app-with-deps";
      fixtureName = "app-with-deps";
      assertions = [
        {
          name = "app:myapp depends on packages:myutil (string interpolation dep)";
          category = "apps";
          jobName = "myapp";
          check = matched: builtins.elem "packages:myutil" matched;
          expected = "packages:myutil in needs";
        }
        {
          name = "myapp package depends on myutil package";
          category = "packages";
          jobName = "myapp";
          check = matched: builtins.elem "packages:myutil" matched;
          expected = "packages:myutil in needs";
        }
        {
          name = "check depends on myutil (via buildInputs)";
          category = "checks";
          jobName = "test-myutil";
          check = matched: builtins.elem "packages:myutil" matched;
          expected = "packages:myutil in needs";
        }
      ];
    })

    (runIntegrationTest {
      name = "integration:package-alias";
      fixtureName = "package-alias";
      assertions = [
        {
          name = "check depends on packages:default (not packages:mylib)";
          category = "checks";
          jobName = "test-mylib";
          check = matched:
            builtins.elem "packages:default" matched
            && !(builtins.elem "packages:mylib" matched);
          expected = "packages:default in needs, packages:mylib NOT in needs";
        }
      ];
    })

    (runIntegrationTest {
      name = "integration:shared-drv-name";
      fixtureName = "shared-drv-name";
      assertions = [
        {
          name = "packages:myapp does NOT depend on checks:myapp (same name, different hash)";
          category = "packages";
          jobName = "myapp";
          check = matched: !(builtins.elem "checks:myapp" matched);
          expected = "checks:myapp NOT in needs";
        }
        {
          name = "checks:myapp does NOT depend on packages:myapp (independent drvs)";
          category = "checks";
          jobName = "myapp";
          check = matched:
            !(builtins.elem "packages:myapp" matched)
            && !(builtins.elem "packages:default" matched);
          expected = "no package deps in needs";
        }
      ];
    })

    (runIntegrationTest {
      name = "integration:with-templates";
      fixtureName = "with-templates";
      assertions = [
        {
          name = "templates:minimal has no deps";
          category = "templates";
          jobName = "minimal";
          check = matched: matched == [ ];
          expected = "empty needs list";
        }
        {
          name = "templates:default has no deps";
          category = "templates";
          jobName = "default";
          check = matched: matched == [ ];
          expected = "empty needs list";
        }
        {
          name = "package has no template deps";
          category = "packages";
          jobName = "hello";
          check = matched: !(lib.any (lib.hasPrefix "templates:") matched);
          expected = "no templates:* in needs";
        }
      ];
    })
  ];

in {
  # Run local fixture tests (fast, no network, no flake eval)
  runLocalTests = let
    failures = builtins.filter (r: !r.success) localTests;
    passes = builtins.filter (r: r.success) localTests;
  in {
    passed = builtins.length passes;
    failed = builtins.length failures;
    total = builtins.length localTests;
    results = localTests;
    summary = lib.concatStringsSep "\n" (map (r: r.message) localTests) + "\n\n"
      + "Results: ${toString (builtins.length passes)}/${
        toString (builtins.length localTests)
      } passed";
  };

  # Run integration tests (slower, requires flake eval + .drv reading)
  runIntegrationTests = let
    failures = builtins.filter (r: !r.success) integrationTests;
    passes = builtins.filter (r: r.success) integrationTests;
  in {
    passed = builtins.length passes;
    failed = builtins.length failures;
    total = builtins.length integrationTests;
    results = integrationTests;
    summary = lib.concatStringsSep "\n" (map (r: r.message) integrationTests)
      + "\n\n" + "Results: ${toString (builtins.length passes)}/${
        toString (builtins.length integrationTests)
      } passed";
  };

  # Run ALL tests
  runAllTests = let
    allTests = localTests ++ integrationTests ++ generatorTests.results;
    failures = builtins.filter (r: !r.success) allTests;
    passes = builtins.filter (r: r.success) allTests;
  in {
    passed = builtins.length passes;
    failed = builtins.length failures;
    total = builtins.length allTests;
    results = allTests;
    summary = ''
      === Local Tests ===
    '' + lib.concatStringsSep "\n" (map (r: r.message) localTests) + "\n\n" + ''
      === Integration Tests ===
    '' + lib.concatStringsSep "\n" (map (r: r.message) integrationTests)
      + "\n\n" + ''
        === Generator and Script Tests ===
      '' + lib.concatStringsSep "\n" (map (r: r.message) generatorTests.results)
      + "\n\n" + "Total: ${toString (builtins.length passes)}/${
        toString (builtins.length allTests)
      } passed";
  };

  # Run generator tests only
  runGeneratorTests = generatorTests;

  # Individual exports for debugging
  inherit matchDeps generatorTests computeDeps testFlake;

  # Export fixtures for inspection
  fixtures = {
    inherit fixture-minimal fixture-shared-drv-name fixture-package-alias
      fixture-nested-chain fixture-diamond-deps fixture-build-inputs
      fixture-string-interpolation fixture-multi-check-deps
      fixture-devshell-deps fixture-app-via-package
      fixture-check-independent fixture-check-depends-on-check
      fixture-app-depends-on-check fixture-devshell-depends-on-check
      fixture-app-depends-on-app fixture-devshell-depends-on-app
      fixture-all-categories fixture-nixos-config fixture-darwin-config
      fixture-only-templates fixture-only-devshells fixture-only-apps
      fixture-empty fixture-apps-default-differs;
  };
}
