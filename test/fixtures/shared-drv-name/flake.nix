# Shared drv name fixture: package and check with same NAME but different hashes
# This is the key edge case - they have the same derivation NAME (e.g., "myapp-0.0.0")
# but different hashes because they're different derivations.
# 
# Expected: package should NOT depend on check (exact key matching only)
{
  description = "Shared drv name test fixture";

  outputs = { self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import <nixpkgs> { inherit system; };

      # Both derivations will have the same NAME in their .drv filename
      # but different hashes because they have different build instructions
      myapp = pkgs.stdenv.mkDerivation {
        name = "myapp-0.0.0"; # Same name
        src = pkgs.writeText "main.c" ''
          int main() { return 0; }
        '';
        unpackPhase = "true";
        buildPhase = "cp $src main.c && $CC -o myapp main.c";
        installPhase = "mkdir -p $out/bin && cp myapp $out/bin/";
      };

      myapp-check = pkgs.stdenv.mkDerivation {
        name = "myapp-0.0.0"; # Same name! Different drv hash though.
        src = pkgs.writeText "test.c" ''
          int main() { return 0; }  // This is a test
        '';
        unpackPhase = "true";
        buildPhase = "cp $src test.c && $CC -o test test.c";
        installPhase = "mkdir -p $out && ./test && touch $out/success";
      };
    in {
      packages.${system} = {
        myapp = myapp;
        default = myapp;
      };

      checks.${system} = { myapp = myapp-check; };
    };
}
