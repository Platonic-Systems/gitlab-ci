# App with deps fixture: app that depends on a package
# Expected: app should have packages:myutil in its needs
{
  description = "App with dependencies test fixture";

  outputs = { self, ... }:
    let
      system = "x86_64-linux";
      pkgs = import <nixpkgs> { inherit system; };

      myutil = pkgs.writeScriptBin "myutil" ''
        #!/bin/sh
        echo "utility output"
      '';

      # Wrapper script that depends on myutil
      myapp = pkgs.writeScriptBin "myapp" ''
        #!/bin/sh
        ${myutil}/bin/myutil
        echo "app done"
      '';
    in {
      packages.${system} = {
        myutil = myutil;
        myapp = myapp;
        default = myapp;
      };

      apps.${system} = {
        myapp = {
          type = "app";
          program = "${myapp}/bin/myapp";
        };
        default = self.apps.${system}.myapp;
      };

      checks.${system} = {
        test-myutil =
          pkgs.runCommand "test-myutil" { buildInputs = [ myutil ]; } ''
            myutil > $out
          '';
      };
    };
}
