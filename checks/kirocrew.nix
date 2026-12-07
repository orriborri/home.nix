{
  pkgs,
  lib,
  self,
  ec2OnX86,
  orreWithGateway,
  ...
}:
{
  kirocrew-ec2-sops = pkgs.writeText "kirocrew-ec2-sops" ec2OnX86.config.system.activationScripts.setupSecrets.text;

  # S7: the workstation gateway runs with agent.sandbox off, so its
  # dashboard must only listen on loopback.
  kirocrew-gateway-loopback =
    let
      env = orreWithGateway.config.systemd.user.services.kirocrew.Service.Environment;
    in
    pkgs.runCommand "check-kirocrew-gateway-loopback"
      {
        rendered = lib.concatStringsSep "\n" env;
        passAsFile = [ "rendered" ];
      }
      ''
        grep -qx 'KIROCREW_BIND=127.0.0.1' "$renderedPath" || {
          echo "kirocrew.service must set KIROCREW_BIND=127.0.0.1; got:" >&2
          grep KIROCREW_BIND "$renderedPath" >&2 || echo "(unset)" >&2
          exit 1
        }
        touch $out
      '';

  # S10: the pinned KiroCrew tag is also pinned to a commit, and the
  # builder refuses a tag that no longer points at it.
  kirocrew-source-pin =
    let
      updater = pkgs.callPackage ../kirocrew-source-build.nix { } {
        pinnedSourceTag = import ../kirocrew-source-tag.nix;
      };
    in
    pkgs.runCommand "check-kirocrew-source-pin" { } ''
      script=${updater}/bin/kirocrew-source-update
      grep -q 'c67c5060a82faf6e5e1bc06077122c473d4ca456' "$script" \
        || { echo "updater does not embed the pinned commit" >&2; exit 1; }
      grep -q 'does not match pinned commit' "$script" \
        || { echo "updater does not verify the tag against the pinned commit" >&2; exit 1; }
      grep -q 'is at .*not pinned commit' "$script" \
        || { echo "updater does not verify an existing release dir against the pinned commit" >&2; exit 1; }
      touch $out
    '';

  # O6: when `git fetch` fails the timer run exits non-zero even though a
  # release is installed, so a stuck tag discovery shows up as a failed
  # unit instead of silently succeeding every day.
  kirocrew-updater-fetch-failure =
    let
      updater = pkgs.callPackage ../kirocrew-source-build.nix { } { };
    in
    pkgs.runCommand "check-kirocrew-updater-fetch-failure"
      {
        nativeBuildInputs = [ pkgs.git ];
      }
      ''
        export HOME=$TMPDIR/home
        root=$HOME/.local/share/kirocrew-source
        mkdir -p "$root/current/.venv/bin" "$HOME/.local/bin"
        printf '#!/bin/sh\n' > "$root/current/.venv/bin/kirocrew"
        chmod +x "$root/current/.venv/bin/kirocrew"
        git init -q "$root/repository"
        git -C "$root/repository" remote add origin "$TMPDIR/does-not-exist"
        if ${updater}/bin/kirocrew-source-update --restart 2> "$TMPDIR/err"; then
          echo "timer run exited 0 although git fetch failed" >&2
          exit 1
        fi
        # ExecStartPre run (no argument): a transient fetch failure must
        # not keep the gateway from starting.
        ${updater}/bin/kirocrew-source-update 2> /dev/null \
          || { echo "start-time run failed on a fetch error with a release installed" >&2; exit 1; }
        grep -q 'could not refresh KiroCrew tags' "$TMPDIR/err" \
          || { echo "no fetch-failure message; got:" >&2; cat "$TMPDIR/err" >&2; exit 1; }
        touch $out
      '';

  # C7: with kirocrew.enable = false no gateway unit is installed, even
  # on the workstation role.
  kirocrew-gateway-gated =
    let
      disabled = orreWithGateway.extendModules {
        modules = [ { kirocrew.enable = lib.mkForce false; } ];
      };
    in
    pkgs.runCommand "check-kirocrew-gateway-gated"
      {
        installed = lib.boolToString (disabled.config.systemd.user.services ? kirocrew);
      }
      ''
        [ "$installed" = false ] || {
          echo "kirocrew.service is installed although kirocrew.enable = false" >&2
          exit 1
        }
        touch $out
      '';

  # D12: the gateway unit builds nothing, so it keeps systemd's default
  # start timeout (the 20 min override belongs to the source updater).
  kirocrew-gateway-default-timeout =
    let
      service = orreWithGateway.config.systemd.user.services.kirocrew.Service;
    in
    pkgs.runCommand "check-kirocrew-gateway-default-timeout"
      {
        hasTimeout = lib.boolToString (service ? TimeoutStartSec);
      }
      ''
        [ "$hasTimeout" = false ] || {
          echo "kirocrew.service overrides TimeoutStartSec; only the source updater builds" >&2
          exit 1
        }
        if grep -n 'first source install' ${self}/kirocrew-service.nix >&2; then
          echo "stale source-install comment in kirocrew-service.nix" >&2
          exit 1
        fi
        touch $out
      '';

  # S4: the global npm agent backends install exact versions.
  acp-backends-pinned = pkgs.runCommand "check-acp-backends-pinned" { } ''
    f=${self}/nixos/kirocrew-gateway.nix
    for v in claudeAcpVersion codexAcpVersion; do
      grep -q "$v = \"[0-9]\+\.[0-9]\+\.[0-9]\+\"" "$f" \
        || { echo "$v is not pinned to x.y.z in kirocrew-gateway.nix" >&2; exit 1; }
    done
    if grep -n 'npm install --global @agentclientprotocol/[a-z-]*$' "$f" >&2; then
      echo "unversioned global npm install" >&2
      exit 1
    fi
    touch $out
  '';

  # S4, T1: one venv-with-stamp builder serves both MCP servers, and
  # each rendered build script keeps its stamp file, stamp value and
  # dependency install frozen to a fixed date, so a deploy rebuilds
  # neither venv.
  mcp-venv-builder-shared =
    let
      mcp = import ../nixos/kirocrew-mcp-servers.nix {
        inherit pkgs;
        kirocrewHome = "/k";
        pastaHome = "/p";
        pastaDataDir = "/p/data";
        vaultCheckout = "/v";
      };
    in
    pkgs.runCommand "check-mcp-venv-builder-shared" { } ''
      f=${self}/nixos/kirocrew-mcp-servers.nix
      n=$(grep -c -- '-m venv' "$f" || true)
      [ "$n" = 1 ] || { echo "expected 1 venv builder, found $n" >&2; exit 1; }
      cfm=${mcp.cfmTipsSourceBuild}/bin/cfm-tips-source-build
      slack=${mcp.slackMcpSourceBuild}/bin/kirocrew-slack-mcp-build
      check() {
        grep -qF -- "$2" "$1" || { echo "$1 lacks: $2" >&2; exit 1; }
      }
      check "$cfm" 'stamp="$venv/.cfm-tips-rev"'
      check "$cfm" 'want="3:dcf19f1ed6905bc0c9f556ac28a1d33dd7128a67"'
      check "$cfm" '--uploaded-prior-to 2026-10-06 -r "$srcRoot/requirements.txt" "mcp<2"'
      check "$slack" 'stamp="$venv/.slack-mcp-src"'
      check "$slack" 'want="3:/nix/store/'
      check "$slack" '--uploaded-prior-to 2026-10-06 "mcp<2"'
      touch $out
    '';

  # S15: the gateway can find the host's systemd-run, which it needs to
  # enforce agent cgroup limits.
  kirocrew-gateway-path-has-systemd-run =
    let
      env = orreWithGateway.config.systemd.user.services.kirocrew.Service.Environment;
    in
    pkgs.runCommand "check-kirocrew-gateway-path-has-systemd-run"
      {
        rendered = lib.concatStringsSep "\n" env;
        passAsFile = [ "rendered" ];
      }
      ''
        path=$(grep '^PATH=' "$renderedPath" | head -1)
        case ":''${path#PATH=}:" in
          *:/usr/bin:*) ;;
          *) echo "gateway PATH lacks /usr/bin (systemd-run): $path" >&2; exit 1 ;;
        esac
        touch $out
      '';

  # S17: the workstation gateway has the same memory caps as the EC2 unit.
  kirocrew-gateway-memory-caps =
    let
      service = orreWithGateway.config.systemd.user.services.kirocrew.Service;
    in
    pkgs.runCommand "check-kirocrew-gateway-memory-caps"
      {
        high = service.MemoryHigh or "unset";
        max = service.MemoryMax or "unset";
      }
      ''
        [ "$high" = 70% ] && [ "$max" = 85% ] || {
          echo "kirocrew.service MemoryHigh=$high MemoryMax=$max, want 70% and 85%" >&2
          exit 1
        }
        touch $out
      '';

  # C6: crew registration runs the agent CLI through a shared helper that
  # bounds it with `timeout 60`, so a hung CLI cannot wedge the unit.
  # Builds on the EC2 config retargeted to x86.
  crew-registration-timeout =
    let
      unit = ec2OnX86.config.systemd.services.kirocrew-register-agents;
      execs = map toString (lib.toList unit.serviceConfig.ExecStart);
    in
    pkgs.runCommand "check-crew-registration-timeout"
      {
        execs = lib.concatStringsSep " " execs;
      }
      ''
        n=0
        for f in $execs; do
          n=$((n + 1))
          grep -q 'timeout 60' "$f" || {
            echo "$f does not bound the CLI with timeout 60" >&2
            exit 1
          }
        done
        [ "$n" = 3 ] || { echo "expected 3 registration scripts, got $n" >&2; exit 1; }
        touch $out
      '';

  # C6: crews register once the gateway is up (the crew-venv symlink only
  # exists after its ExecStartPre), from one oneshot unit that runs the
  # three registration scripts; activation only writes the specs.
  crew-registration-service =
    let
      cfg = ec2OnX86.config;
      unit = cfg.systemd.services.kirocrew-register-agents or null;
      scripts = cfg.system.activationScripts;
    in
    pkgs.runCommand "check-crew-registration-service"
      {
        present = lib.boolToString (unit != null);
        after = lib.concatStringsSep " " (unit.after or [ ]);
        execs = toString (builtins.length (lib.toList (unit.serviceConfig.ExecStart or [ ])));
        activation = lib.concatStringsSep "\n" [
          scripts.kirocrew-review-agents.text
          scripts.kirocrew-dev-crew.text
          scripts.kirocrew-assistant.text
        ];
        passAsFile = [ "activation" ];
      }
      ''
        [ "$present" = true ] || { echo "systemd.services.kirocrew-register-agents is missing" >&2; exit 1; }
        case " $after " in *" kirocrew-gateway.service "*) ;; *) echo "kirocrew-register-agents is not ordered after kirocrew-gateway.service ($after)" >&2; exit 1;; esac
        [ "$execs" = 3 ] || { echo "kirocrew-register-agents has $execs ExecStart entries, want 3" >&2; exit 1; }
        if grep -q 'agent create' "$activationPath"; then
          echo "an activation script still registers crews" >&2
          exit 1
        fi
        touch $out
      '';

  # O1: the source updater prunes old release worktrees, keeping the
  # current and previous releases and recent `.stale-*` moves aside.
  kirocrew-prune-releases =
    let
      prune = import ../kirocrew-prune-releases.nix { inherit pkgs; };
    in
    pkgs.runCommand "check-kirocrew-prune-releases"
      {
        nativeBuildInputs = [
          pkgs.git
          pkgs.coreutils
        ];
        inherit prune;
      }
      ''
        export HOME=$TMPDIR GIT_CONFIG_GLOBAL=/dev/null
        repo=$TMPDIR/repo
        rel=$TMPDIR/releases
        git init -q "$repo"
        git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
        mkdir -p "$rel/v1" "$rel/v2" "$rel/v3" "$rel/v0.stale-new" "$rel/v0.stale-old"
        touch -d '10 days ago' "$rel/v0.stale-old"
        "$prune/bin/kirocrew-prune-releases" "$rel" "$rel/v3" "$rel/v2" "$repo"
        got=$(ls "$rel" | tr '\n' ' ')
        want="v0.stale-new v2 v3 "
        [ "$got" = "$want" ] || { echo "kept: $got; want: $want" >&2; exit 1; }
        # no previous release, empty current: must not delete everything
        "$prune/bin/kirocrew-prune-releases" "$rel" "$rel/v3" "" "$repo"
        [ -d "$rel/v3" ] || { echo "current release was pruned" >&2; exit 1; }
        touch $out
      '';

  # repo-sync: a checkout whose only changes are code-review-graph's
  # own edits is still fast-forwarded; real local work is preserved.
  checkout-update =
    pkgs.runCommand "check-checkout-update"
      {
        nativeBuildInputs = [
          pkgs.git
          (import ../nixos/kirocrew-checkout-update.nix { inherit pkgs; })
        ];
      }
      ''
        bash ${../nixos/tests/checkout-update.sh}
        touch $out
      '';

  # C23: the agent specs do not set env.KIROCREW_HOME on the @kirocrew-core
  # MCP entry (the gateway drops the reserved KIROCREW_ namespace), and
  # no caller passes a crewHome for it.
  agent-specs-no-kirocrew-home =
    let
      specs = builtins.readFile ../kirocrew-agent-specs.nix;
      callers = lib.concatMapStringsSep "\n" (f: builtins.readFile f) [
        ../kirocrew-agents-workstation.nix
        ../nixos/kirocrew-assistant.nix
        ../nixos/kirocrew-dev-crew.nix
        ../nixos/kirocrew-review-agents.nix
      ];
    in
    pkgs.runCommand "check-agent-specs-no-kirocrew-home"
      {
        inherit specs callers;
        passAsFile = [
          "specs"
          "callers"
        ];
      }
      ''
        if grep -n 'KIROCREW_HOME\|crewHome' "$specsPath" >&2; then
          echo "kirocrew-agent-specs.nix still handles KIROCREW_HOME/crewHome" >&2
          exit 1
        fi
        if grep -n 'inherit kirocrewBin crewHome' "$callersPath" >&2; then
          echo "a caller still passes crewHome to the specs" >&2
          exit 1
        fi
        touch $out
      '';

  # O9: the pinned skills sync runs at login and on switch (the pin is part
  # of the unit), not every 15 minutes.
  skill-sync-no-timer =
    let
      hm = orreWithGateway.config.systemd.user;
    in
    pkgs.runCommand "check-skill-sync-no-timer"
      {
        timer = lib.boolToString (hm.timers ? kirocrew-skill-sync);
        service = lib.boolToString (hm.services ? kirocrew-skill-sync);
        wantedBy = lib.concatStringsSep "," hm.services.kirocrew-skill-sync.Install.WantedBy;
      }
      ''
        [ "$timer" = false ] || { echo "kirocrew-skill-sync.timer still exists" >&2; exit 1; }
        [ "$service" = true ] || { echo "kirocrew-skill-sync.service is gone" >&2; exit 1; }
        [ "$wantedBy" = default.target ] || { echo "service WantedBy is '$wantedBy'" >&2; exit 1; }
        touch $out
      '';

  # C24: the workstation does not install an agent spec whose rulepack
  # skill only the headless hosts ship.
  workstation-agents-no-design-sage =
    let
      script = orreWithGateway.config.home.activation.kirocrewAgents.data;
    in
    pkgs.runCommand "check-workstation-agents-no-design-sage"
      {
        inherit script;
        passAsFile = [ "script" ];
      }
      ''
        if grep -n 'review-design-sage' "$scriptPath" >&2; then
          echo "workstation still installs review-design-sage" >&2
          exit 1
        fi
        grep -q 'architect' "$scriptPath" \
          || { echo "sanity: other agents missing from the script" >&2; exit 1; }
        touch $out
      '';
}
