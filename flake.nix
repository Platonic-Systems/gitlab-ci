{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  outputs = inputs:
    let
      system = "x86_64-linux";
      pkgs = import inputs.nixpkgs { inherit system; };
    in {
      apps.${system}.gitlab-ci = {
        type = "app";
        program = toString (import ./gitlab-ci.nix pkgs);
      };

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
