# test/default.nix
#
# Test suite for gitlab-ci.nix dependency computation
#
{ pkgs ? import <nixpkgs> { } }:

let
  lib = pkgs.lib;

  # Import the deps computation module
  computeDeps = import ../gitlab-ci-deps.nix;

  # Test helper: check that a job's needs don't include any checks when it's a package
  assertPackagesDontNeedChecks = { name, result }:
    let
      checkJobNames =
        map (n: "checks:${n}") (builtins.attrNames (result.checks or { }));

      # For each package, verify its matched deps don't include checks
      packageProblems = lib.concatLists (lib.mapAttrsToList (pkgName: pkgInfo:
        let
          deps = pkgInfo.deps or [ ];
          # Get the check keys
          checkKeys = lib.mapAttrsToList (n: v: v.key) (result.checks or { });
          checkNames = lib.mapAttrsToList
            (n: v: lib.removePrefix (builtins.substring 0 33 v.key) v.key)
            (result.checks or { });

          # Find if any dep matches a check by key
          matchedCheckKeys =
            builtins.filter (d: builtins.elem d checkKeys) deps;
          # Find if any dep matches a check by name (the problematic case)
          depNames =
            map (d: lib.removePrefix (builtins.substring 0 33 d) d) deps;
          matchedCheckNames =
            builtins.filter (n: builtins.elem n checkNames) depNames;
        in if matchedCheckKeys != [ ] then
          [
            "packages:${pkgName} has check deps by key: ${
              toString matchedCheckKeys
            }"
          ]
        else if matchedCheckNames != [ ] then
          [
            "packages:${pkgName} has check deps by name collision: ${
              toString matchedCheckNames
            }"
          ]
        else
          [ ]) (result.packages or { }));

      # Same for apps
      appProblems = lib.concatLists (lib.mapAttrsToList (appName: appInfo:
        let
          deps = appInfo.deps or [ ];
          checkKeys = lib.mapAttrsToList (n: v: v.key) (result.checks or { });
          checkNames = lib.mapAttrsToList
            (n: v: lib.removePrefix (builtins.substring 0 33 v.key) v.key)
            (result.checks or { });
          matchedCheckKeys =
            builtins.filter (d: builtins.elem d checkKeys) deps;
          depNames =
            map (d: lib.removePrefix (builtins.substring 0 33 d) d) deps;
          matchedCheckNames =
            builtins.filter (n: builtins.elem n checkNames) depNames;
        in if matchedCheckKeys != [ ] then
          [
            "apps:${appName} has check deps by key: ${
              toString matchedCheckKeys
            }"
          ]
        else if matchedCheckNames != [ ] then
          [
            "apps:${appName} has check deps by name collision: ${
              toString matchedCheckNames
            }"
          ]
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
  inherit testFlake computeDeps assertPackagesDontNeedChecks;
}
