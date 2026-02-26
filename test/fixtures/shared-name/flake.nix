# Shared name fixture: package and check with same derivation NAME but different hashes
# This is the critical edge case - they must NOT depend on each other
{
  description = "Shared drv name test fixture";

  outputs = { self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import <nixpkgs> { inherit system; };

      # Package named "myapp"
      myapp-pkg = pkgs.stdenv.mkDerivation {
        name = "myapp"; # Same name as check below
        src = pkgs.writeText "main.c" ''
          #include <stdio.h>
          int main() { printf("myapp package\n"); return 0; }
        '';
        unpackPhase = "true";
        buildPhase = "cp $src main.c && $CC -o myapp main.c";
        installPhase = "mkdir -p $out/bin && cp myapp $out/bin/";
      };

      # Check ALSO named "myapp" but with different content = different hash
      myapp-check = pkgs.stdenv.mkDerivation {
        name = "myapp"; # Same name! Different hash though.
        src = pkgs.writeText "test.c" ''
          #include <stdio.h>
          int main() { printf("myapp check\n"); return 0; }
        '';
        unpackPhase = "true";
        buildPhase = "cp $src test.c && $CC -o test test.c";
        installPhase = "mkdir -p $out && ./test && touch $out/success";
      };
    in {
      packages.${system} = {
        myapp = myapp-pkg;
        default = myapp-pkg;
      };

      checks.${system} = {
        myapp = myapp-check;
        # This check actually depends on the package
        test-pkg =
          pkgs.runCommand "test-pkg" { buildInputs = [ myapp-pkg ]; } ''
            myapp > $out
          '';
      };
    };
}
