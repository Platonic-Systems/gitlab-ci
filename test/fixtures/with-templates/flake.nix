# Fixture with templates
{
  description = "Test fixture with templates";

  outputs = { self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import <nixpkgs> { inherit system; };
    in {
      packages.${system} = {
        hello = pkgs.writeScriptBin "hello" ''
          #!/bin/sh
          echo "Hello from template fixture"
        '';
        default = self.packages.${system}.hello;
      };

      templates = {
        minimal = {
          path = ./templates/minimal;
          description = "A minimal flake template";
        };
        default = {
          path = ./templates/minimal;
          description = "Default template (same as minimal)";
        };
      };
    };
}
