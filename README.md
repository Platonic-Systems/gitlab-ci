# Automatic Flake GitLab CI

## Usage

Include the following in the root of your project as `.gitlab-ci.yml`

```yaml
stages:
  - configure
  - build

configure:
  stage: configure
  script: nix run .#gitlab-ci > configured.yml
  artifacts:
    paths:
      - configured.yml

build:
  stage: build
  trigger:
    include:
      - artifact: configured.yml
        job: configure
```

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
