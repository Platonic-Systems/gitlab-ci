# Check chain fixture: check depends on another check
# Tests check-to-check dependencies
{
  description = "Check chain test fixture";

  outputs = { self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import <nixpkgs> { inherit system; };

      mylib = pkgs.writeScriptBin "mylib" ''
        #!/bin/sh
        echo "mylib output"
      '';

      # First check - generates test data
      genTestData = pkgs.runCommand "gen-test-data" { } ''
        mkdir -p $out
        echo "test data content" > $out/data.txt
      '';

      # Second check - uses the test data from first check
      integration = pkgs.runCommand "integration" { } ''
        cat ${genTestData}/data.txt
        echo "integration passed"
        touch $out
      '';
    in {
      packages.${system} = {
        inherit mylib;
        default = mylib;
      };

      checks.${system} = {
        gen-test-data = genTestData;
        integration = integration;
        # Unit test depends only on mylib
        unit = pkgs.runCommand "unit" { buildInputs = [ mylib ]; } ''
          mylib > $out
        '';
      };
    };
}
