# Minimal fixture: basic package with a check
# Expected: check and package are independent (different drvs)
{
  description = "Minimal test fixture";

  outputs = { self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import <nixpkgs> { inherit system; };
    in {
      packages.${system} = {
        hello = pkgs.writeScriptBin "hello" ''
          #!/bin/sh
          echo "Hello from minimal fixture"
        '';
        default = self.packages.${system}.hello;
      };

      checks.${system} = {
        test-hello = pkgs.runCommand "test-hello" { } ''
          echo "Testing hello..."
          touch $out
        '';
      };
    };
}
