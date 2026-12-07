# Split flake checks out of flake.nix

## Problem

`flake.nix` is 2521 lines. Lines 239-2356 are one `checks.x86_64-linux` let
block holding 77 checks. Finding a check, or the checks for one module, means
scrolling one file, and every check edit touches the file that also defines
every output.

7 of the 77 checks grep a module's source text instead of its evaluated or
built output. They break on harmless rewrites and pass on regressions written
differently.

## Goal

- `flake.nix` keeps the shared check context and one import line per area.
- Each area's checks live in `checks/<area>.nix`.
- The 7 source-text checks either test evaluated/built output or are deleted
  with a recorded reason.

## Areas (77 checks)

Grouping from check names (`flake.nix` as of a5f0071):

| File | Count | Checks |
|---|---|---|
| `checks/home.nix` | 20 | zsh-*, ssh-*, clone-activation-*, activation-reports-failures, docker-host-uid-agnostic, gpg-agent-headless, hm-nix-profile-add, htop-is-btm, monitors-installed, no-dead-aliases, no-duplicate-session-vars, no-pipx-tzdata-activation, no-readpeak-migration, no-role-session-variable, unit-path-follows-username |
| `checks/kirocrew.nix` | 17 | kirocrew-*, crew-registration-*, acp-backends-pinned, agent-specs-no-kirocrew-home, checkout-update, mcp-venv-builder-shared, skill-sync-no-timer, workstation-agents-no-design-sage |
| `checks/ec2.nix` | 12 | ec2-*, claude-remote-sandbox |
| `checks/nvim.nix` | 10 | nvim-* |
| `checks/repo.nix` | 9 | format, github-workflows, no-dead-inputs, no-unused-overlay, renovate-single-bump-mechanism, repo-hygiene, update-sh-* |
| `checks/pasta-crg.nix` | 7 | pasta-*, crg-* |
| `checks/vault.nix` | 2 | vault-drive-export-* |

## Shape

Each area file is a function of the shared context and returns an attrset of
checks:

```nix
# checks/nvim.nix
{ pkgs, lib, self, ... }:
{
  nvim-single-module = ...;
}
```

`flake.nix` builds the context once (`pkgs`, `lib`, `self`, `evalCheck`,
`ec2OnX86`, `orreWithGateway`) and merges the files:

```nix
checks.x86_64-linux =
  let ctx = { ... }; in
  lib.foldl' (acc: f: acc // import f ctx) { } [
    ./checks/home.nix
    ./checks/kirocrew.nix
    ...
  ];
```

No `checks/default.nix`: AGENTS.md rules out default.nix aggregators.

## Out of scope

- Changing what any check asserts during the move (issue 01).
- Checks on other systems; only `x86_64-linux` has checks.

## Verification

- `nix flake check` passes.
- Check names are identical before and after the move:
  `nix eval .#checks.x86_64-linux --apply builtins.attrNames --json`.
- For checks that do not interpolate `${self}`, drvPaths are identical before
  and after the move (relative paths become `../`, same store content).
