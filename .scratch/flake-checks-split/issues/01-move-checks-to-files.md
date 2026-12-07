# 01: Move checks into checks/<area>.nix

**What to build:** Move the 77 checks out of `flake.nix:239-2356` into the 7
area files listed in `../spec.md`, unchanged except for relative paths
(`./x` → `../x`). `flake.nix` keeps the shared context and the import list.

**Blocked by:** none

**Status:** done

- [x] Record before: `nix eval .#checks.x86_64-linux --apply builtins.attrNames --json` and the drvPath of each check
- [x] Each area file holds exactly the checks the spec table lists
- [x] Check names identical after (diff the two JSON lists)
- [x] drvPaths identical for every check that does not interpolate `${self}`
- [x] `nix fmt` clean
- [x] `nix flake check` passes
- [x] `flake.nix` under about 450 lines (472: the generated home-*/nixos-*/hm-sops-* checks and shared context stay)

Estimate: about 1 hour. Mechanical; one commit per area keeps review small.

## Comments

**2026-12-07:** Moved with a script that splits at each check name, keeping
its leading comments, dedents, and rewrites `./x` path literals to `../x`.
Before/after `nix eval .#checks.x86_64-linux --apply 'cs: builtins.mapAttrs
(n: v: v.drvPath) cs' --json`: same 90 names; drvPaths differ for exactly the
10 checks that interpolate `${self}` (the flake source changed), identical for
the other 80. `nix flake check`: all checks passed. deadnix and statix
(`nix run nixpkgs#...`) clean on `flake.nix` and `checks/`. One commit, not one
per area: the move is mechanical and verified by drvPath identity.
