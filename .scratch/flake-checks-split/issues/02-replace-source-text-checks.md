# 02: Replace source-text checks

**What to build:** For each check below, either assert on evaluated or built
output, or delete it and record why the regression it guarded cannot return.
Read the BACKLOG item named in each check's comment first; it says what broke.

**Blocked by:** 01

**Status:** ready-for-agent

| Check | Greps | Candidate replacement |
|---|---|---|
| `pasta-pinned` | `nixos/pasta.nix` for `pastaRev = "<40 hex>"` | Assert the pasta source derivation's `rev` attribute is 40 hex |
| `acp-backends-pinned` | `nixos/kirocrew-gateway.nix` for `x.y.z` versions | Grep the rendered gateway unit/script for `@x.y.z` installs |
| `crg-pinned` | `nixos/kirocrew-code.nix` imports `crg-version.nix`, no hardcoded version | Assert the rendered install script uses `import ./crg-version.nix` value and `--exclude-newer` |
| `mcp-venv-builder-shared` | source of the venv builder | Compare the two rendered build scripts' stamp lines |
| `ec2-no-empty-authorized-keys` | `nixos/kirocrew-security.nix` contains `authorizedKeys` | Assert `ec2OnX86.config.users.users.*.openssh.authorizedKeys.keys` has no empty list declared |
| `agent-specs-no-kirocrew-home` | 4 agent spec files' text | Check the evaluated agent specs for `/home/kirocrew` |
| `renovate-single-bump-mechanism` | `renovate.json` text | Parse with `builtins.fromJSON` and assert on fields (still source, but structured) |

Not in scope: `repo-hygiene`, `no-dead-inputs`, `no-unused-overlay`, `format`.
They check the repository itself, so reading source is their job.

- [ ] Each of the 7 is replaced or deleted, with the reason in the commit message
- [ ] Each replacement fails when the regression is reintroduced (break it by hand once, see it fail, revert)
- [ ] `nix flake check` passes

Estimate: about 5-10 minutes per check, about 1 hour total.

## Comments
