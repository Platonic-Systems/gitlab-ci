# Chain fixture: A depends on B depends on C
# Tests transitive dependency resolution
{
  description = "Dependency chain test fixture";

  outputs = { self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import <nixpkgs> { inherit system; };

      # pkgC - base library
      pkgC = pkgs.writeScriptBin "pkgC" ''
        #!/bin/sh
        echo "I am pkgC"
      '';

      # pkgB - depends on pkgC via string interpolation
      pkgB = pkgs.writeScriptBin "pkgB" ''
        #!/bin/sh
        ${pkgC}/bin/pkgC
        echo "I am pkgB"
      '';

      # pkgA - depends on pkgB via string interpolation
      pkgA = pkgs.writeScriptBin "pkgA" ''
        #!/bin/sh
        ${pkgB}/bin/pkgB
        echo "I am pkgA"
      '';
    in {
      packages.${system} = {
        inherit pkgA pkgB pkgC;
        default = pkgA;
      };

      checks.${system} = {
        # Check depends on pkgA
        test-chain = pkgs.runCommand "test-chain" { buildInputs = [ pkgA ]; } ''
          pkgA > $out
        '';
      };

      apps.${system} = {
        myapp = {
          type = "app";
          program = "${pkgA}/bin/pkgA";
        };
        default = self.apps.${system}.myapp;
      };
    };
}
