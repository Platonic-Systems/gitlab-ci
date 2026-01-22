# Package alias fixture: default and named packages pointing to same drv
# Expected: packages:default should win when same drv key is shared
{
  description = "Package alias test fixture";

  outputs = { self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import <nixpkgs> { inherit system; };

      mylib = pkgs.writeScriptBin "mylib" ''
        #!/bin/sh
        echo "I am mylib"
      '';
    in {
      packages.${system} = {
        # Both point to the exact same derivation
        mylib = mylib;
        default = mylib;
      };

      checks.${system} = {
        test-mylib =
          pkgs.runCommand "test-mylib" { buildInputs = [ mylib ]; } ''
            mylib
            touch $out
          '';
      };
    };
}
