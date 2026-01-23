<div align="center">
  <img src="gitlab-ci.nix.png" width="400">
</div>

# Automatic Flake GitLab CI

Generates `.gitlab-ci.yml` from your flake outputs with automatic dependency tracking.

## Usage

Add the following flake input:

```nix
gitlab-ci = {
  url = "git+ssh://git@gitlab.platonic.systems/platonic/gitlab-ci.nix";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

And include it as an app in your flake outputs:

```nix
inputs@{ gitlab-ci, ... }:
{
  apps = {
    inherit (gitlab-ci.apps.x86_64-linux) gitlab-ci;
  };
}
```

Then generate your CI config:

```bash
nix run .#gitlab-ci > .gitlab-ci.yml
```

## What Gets Generated

The generator automatically creates CI jobs for:

- **packages** - Built in the `build` stage
- **checks** - Built in the `test` stage
- **devShells** - Built in the `build` stage
- **apps** - Verified in the `test` stage

Jobs include automatic `needs:` dependencies based on derivation inputs, so checks that depend on packages will wait for those packages to build first.

Additionally, these jobs are always included:

- `flake:show` - Validates flake structure (build stage)
- `flake:check` - Runs `nix flake check` (validate stage)
- `gitlab-ci:check` - Verifies `.gitlab-ci.yml` is up to date (validate stage)

## Custom GitLab Configuration

You can extend the generated config by adding a `gitlab` output to your flake. This lets you add custom jobs, stages, or override any generated configuration.

```nix
{
  outputs = inputs: {
    # ... your packages, checks, apps, etc.

    gitlab = {
      # Add custom stages (merges with defaults: build, test, validate)
      stages = [
        "build"
        "test"
        "validate"
        "deploy"
      ];

      # Add custom jobs
      deploy = {
        stage = "deploy";
        script = [ "nix run .#deploy -L" ];
        rules = [
          { "if" = "$CI_COMMIT_BRANCH == \"master\""; }
        ];
      };

      # Override variables
      variables = {
        NIX_CONFIG = "experimental-features = nix-command flakes";
        CUSTOM_VAR = "value";
      };
    };
  };
}
```

The merge order is: defaults -> generated jobs -> custom `gitlab` config. Your custom config takes precedence, so you can override any generated settings.
