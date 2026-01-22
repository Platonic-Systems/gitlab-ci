# test/default.nix
#
# Test suite for gitlab-ci.nix dependency computation
#
# Tests that the final matched dependencies are correct (exact key matching only).
#
{ pkgs ? import <nixpkgs> { } }:

let
  lib = pkgs.lib;

  # Import the deps computation module
  computeDeps = import ../gitlab-ci-deps.nix;

  # Simulate the shell script's exact key matching logic
  # Returns the job names that would be in "needs" for a given job
  matchDeps = { result, category, jobName }:
    let
      jobInfo = result.${category}.${jobName} or { deps = [ ]; };
      deps = jobInfo.deps or [ ];

      # Build KEY_TO_JOB map exactly as shell script does:
      # 1. Process checks first
      # 2. Then packages (non-default)
      # 3. Then packages:default last
      checksMap = lib.mapAttrs' (n: v: lib.nameValuePair v.key "checks:${n}")
        (result.checks or { });
      packagesNonDefault =
        lib.filterAttrs (n: v: n != "default") (result.packages or { });
      packagesMap =
        lib.mapAttrs' (n: v: lib.nameValuePair v.key "packages:${n}")
        packagesNonDefault;
      defaultMap = if (result.packages or { }) ? default then {
        ${result.packages.default.key} = "packages:default";
      } else
        { };

      # Merge in order: checks, then packages, then default (later wins)
      keyToJob = checksMap // packagesMap // defaultMap;

      # Match deps using exact key only
      selfKey = jobInfo.key or "";
      matchedJobs = lib.filter (j: j != "${category}:${jobName}") (lib.concatMap
        (depKey: if keyToJob ? ${depKey} then [ keyToJob.${depKey} ] else [ ])
        deps);
    in lib.unique matchedJobs;

  # Test helper: check that packages/apps don't have checks in their matched needs
  assertPackagesDontNeedChecks = { name, result }:
    let
      # For each package, get its matched needs and check for checks
      packageProblems = lib.concatLists (lib.mapAttrsToList (pkgName: pkgInfo:
        let
          matchedNeeds = matchDeps {
            inherit result;
            category = "packages";
            jobName = pkgName;
          };
          checkNeeds =
            builtins.filter (n: lib.hasPrefix "checks:" n) matchedNeeds;
        in if checkNeeds != [ ] then
          [ "packages:${pkgName} needs checks: ${toString checkNeeds}" ]
        else
          [ ]) (result.packages or { }));

      # Same for apps
      appProblems = lib.concatLists (lib.mapAttrsToList (appName: appInfo:
        let
          matchedNeeds = matchDeps {
            inherit result;
            category = "apps";
            jobName = appName;
          };
          checkNeeds =
            builtins.filter (n: lib.hasPrefix "checks:" n) matchedNeeds;
        in if checkNeeds != [ ] then
          [ "apps:${appName} needs checks: ${toString checkNeeds}" ]
        else
          [ ]) (result.apps or { }));

      allProblems = packageProblems ++ appProblems;
    in if allProblems == [ ] then {
      success = true;
      message = "${name}: PASS - no packages/apps depend on checks";
    } else {
      success = false;
      message = ''
        ${name}: FAIL
          ${lib.concatStringsSep "\n  " allProblems}'';
    };

  # Run tests for a flake
  testFlake = { name, flakeUrl, system ? "x86_64-linux" }:
    let result = computeDeps { inherit flakeUrl system; };
    in assertPackagesDontNeedChecks { inherit name result; };

in {
  # Test runner
  runTests = flakes:
    let
      results = map testFlake flakes;
      failures = builtins.filter (r: !r.success) results;
      passes = builtins.filter (r: r.success) results;
    in {
      passed = builtins.length passes;
      failed = builtins.length failures;
      total = builtins.length results;
      results = results;
      summary = lib.concatStringsSep "\n" (map (r: r.message) results) + "\n\n"
        + "Results: ${toString (builtins.length passes)}/${
          toString (builtins.length results)
        } passed";
    };

  # Individual test for debugging
  inherit testFlake computeDeps assertPackagesDontNeedChecks matchDeps;
}
