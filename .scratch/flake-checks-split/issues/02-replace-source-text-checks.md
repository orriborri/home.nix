# 02: Replace source-text checks

**What to build:** For each check below, either assert on evaluated or built
output, or delete it and record why the regression it guarded cannot return.
Read the BACKLOG item named in each check's comment first; it says what broke.

**Blocked by:** 01

**Status:** done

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

- [x] Each of the 7 is replaced or deleted, with the reason in the commit message
- [x] Each replacement fails when the regression is reintroduced (break it by hand once, see it fail, revert)
- [x] `nix flake check` passes

Estimate: about 5-10 minutes per check, about 1 hour total.

## Comments

**2026-12-07:**

| Check | Outcome |
|---|---|
| `pasta-pinned` | Reads the `pasta-daemon` ExecStartPre script: no `srcRoot ... origin HEAD`, and `reset --hard <40 hex>` |
| `crg-pinned` | Reads the `code-review-graph-install` ExecStart script: `--exclude-newer`, and `"code-review-graph==<crg-version.nix>"` |
| `acp-backends-pinned` | Reads the `kirocrew-agent-backends` ExecStartPre of `kirocrew-gateway`: both `install_acp` lines at x.y.z, no unversioned npm install |
| `mcp-venv-builder-shared` | Dropped the source count of `-m venv`; that is code structure, not behaviour. The rendered-script assertions stay |
| `agent-specs-no-kirocrew-home` | Evaluates the specs; no spec or MCP entry sets a `KIROCREW_` env key. The caller grep is gone: the specs function takes only `kirocrewBin`, so a caller passing `crewHome` already fails evaluation |
| `ec2-no-empty-authorized-keys` | Deleted. An empty `authorizedKeys` stub has no runtime effect, so no evaluated-config check can see it, and the comment allows deliberate keys. `ec2-firewall-no-inbound-tcp` covers the SSM-only model |
| `renovate-single-bump-mechanism` | Kept: it already parses `renovate.json` with `builtins.fromJSON`, and that file is Renovate's input |

Each rewrite was broken by hand (sed on the module, build the check, `git
checkout` the file): pasta origin HEAD, pasta non-hex rev, crg hardcoded
2.3.7, crg without `--exclude-newer`, acp `latest`, acp unversioned npm
install, `env.KIROCREW_HOME` on the core MCP entry. All 7 failed with their
message. `nix flake check`: all checks passed (89 checks: 90 minus the deleted
one). deadnix and statix clean.
