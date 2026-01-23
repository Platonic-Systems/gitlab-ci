{
  description = "A flake with automatic GitLab CI generation";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    gitlab-ci = {
      url = "git+ssh://git@gitlab.platonic.systems/platonic/gitlab-ci.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, gitlab-ci }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
    in {
      # Example package
      packages.${system} = {
        hello = pkgs.writeShellScriptBin "hello" ''
          echo "Hello from my flake!"
        '';
        default = self.packages.${system}.hello;
      };

      # Example check
      checks.${system}.test = pkgs.runCommand "test" { } ''
        echo "Running tests..."
        touch $out
      '';

      # Inherit the gitlab-ci app to enable: nix run .#gitlab-ci > .gitlab-ci.yml
      apps.${system} = { inherit (gitlab-ci.apps.${system}) gitlab-ci; };

      # Optional: customize your CI config
      # gitlab = {
      #   stages = [ "build" "test" "validate" "deploy" ];
      #   deploy = {
      #     stage = "deploy";
      #     script = [ "nix run .#deploy -L" ];
      #     rules = [{ "if" = ''$CI_COMMIT_BRANCH == "master"''; }];
      #   };
      # };
    };
}
