# Automatic Flake GitLab CI

## Usage

Add the following flake input

```nix
gitlab-ci = {
  url = "git+ssh://git@gitlab.platonic.systems/platonic/gitlab-ci.nix";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

And include it as an app, in the `apps` section

```nix
inputs@{ gitlab-ci, ... }:
{
  apps = {
    inherit (gitlab-ci.apps.x86_64-linux) gitlab-ci;
  };
}
```
then run

```bash
nix run .#gitlab-ci > .gitlab-ci.yml
```
