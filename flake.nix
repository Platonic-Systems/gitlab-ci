{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    deadnix = { url = "github:astro/deadnix"; inputs.nixpkgs.follows = "nixpkgs"; };
  };

  outputs = { self, nixpkgs, deadnix }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
    in {
      apps.${system}.gitlab-ci = {
        type = "app";
        program = toString (import ./gitlab-ci.nix pkgs);
      };

      checks.${system}.deadnix = pkgs.runCommand "check-deadnix" {
        nativeBuildInputs = [ deadnix.packages.${system}.deadnix ];
      } ''
        deadnix --fail ${self}
        touch $out
      '';

      templates = {
        default = {
          path = ./templates/default;
          description = "A flake with automatic GitLab CI generation";
        };
      };

      gitlab = prev: prev // {
        stages = prev.stages ++ [ "deploy" ];
        deploy = {
          stage = "deploy";
          script = [ "echo deployed" ];
          rules = [{ "if" = ''$CI_COMMIT_BRANCH == "master"''; }];
        };
      };
    };
}
