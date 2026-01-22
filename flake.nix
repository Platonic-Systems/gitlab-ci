{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  outputs = inputs: {
    apps.x86_64-linux.gitlab-ci = {
      type = "app";
      program = toString (import ./gitlab-ci.nix (import inputs.nixpkgs { system = "x86_64-linux"; }));
    };
    gitlab = {
      stages = [
        "build"
        "test"
        "validate"
        "deploy"
      ];
      deploy = {
        stage = "deploy";
        script = ["nix run .#staging -L"];
        rules = [
           { "if" = "$CI_COMMIT_BRANCH == \"master\""; }
        ];
      };
    };
  };
}
