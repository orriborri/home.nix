{
  pkgs,
  lib,
  self,
  ec2OnX86,
  ...
}:
{
  # The workstation pasta unit builds into its own target dir, so dev
  # builds with other RUSTFLAGS/env in ~/code/pasta/target don't
  # invalidate its cache, and `kb` on PATH is the daemon's own build.
  pasta-own-target-dir =
    let
      hm = self.homeConfigurations.orre.config;
      dir = "${hm.home.homeDirectory}/code/pasta/target/service";
    in
    pkgs.runCommand "check-pasta-own-target-dir"
      {
        start = lib.head hm.systemd.user.services.pasta.Service.ExecStart;
        sessionPath = lib.concatStringsSep ":" hm.home.sessionPath;
      }
      ''
        grep -qF 'export CARGO_TARGET_DIR=${dir}' "$start" \
          || { echo "pasta-start does not set CARGO_TARGET_DIR=${dir}" >&2; exit 1; }
        grep -qF 'exec ${dir}/release/pasta-backend' "$start" \
          || { echo "pasta-start does not exec from ${dir}" >&2; exit 1; }
        grep -qE '/bin/nice -n 19 cargo build .*-p kb-mcp' "$start" \
          || { echo "pasta-start does not build kb-mcp under nice -n 19" >&2; exit 1; }
        case ":$sessionPath:" in
          *":${dir}/release:"*) ;;
          *) echo "sessionPath lacks ${dir}/release: $sessionPath" >&2; exit 1 ;;
        esac
        touch $out
      '';

  # code-review-graph refreshes after every pull (ff pull -> post-merge,
  # rebase pull -> post-rewrite), via a config hook that runs alongside
  # repo hooks (core.hooksPath / .git/hooks) instead of replacing them.
  crg-update-on-pull =
    pkgs.runCommand "check-crg-update-on-pull"
      {
        nativeBuildInputs = [ pkgs.git ];
        gitconfig = self.homeConfigurations.orre.config.xdg.configFile."git/config".source;
      }
      ''
        ev=$({ git config -f "$gitconfig" --get-all hook.crg-update.event || true; } | sort | tr '\n' ' ')
        [ "$ev" = "post-merge post-rewrite " ] \
          || { echo "hook.crg-update.event is '$ev', want post-merge post-rewrite" >&2; exit 1; }
        git config -f "$gitconfig" hook.crg-update.command | grep -qF 'code-review-graph update' \
          || { echo "hook.crg-update.command does not run code-review-graph update" >&2; exit 1; }
        touch $out
      '';

  # S4: the headless pasta build is pinned to a commit, not origin HEAD.
  pasta-pinned =
    let
      pre = ec2OnX86.config.systemd.services.pasta-daemon.serviceConfig.ExecStartPre;
      script = if builtins.isList pre then builtins.head pre else pre;
    in
    pkgs.runCommand "check-pasta-pinned" { inherit script; } ''
      f=$script
      if grep -n 'srcRoot.*origin HEAD' "$f" >&2; then
        echo "pasta build still follows origin HEAD" >&2
        exit 1
      fi
      grep -q 'reset --hard [0-9a-f]\{40\}$' "$f" \
        || { echo "pasta build does not reset to a 40-hex commit" >&2; exit 1; }
      touch $out
    '';

  # C11/S4: the EC2 install uses the version in crg-version.nix and
  # freezes its dependencies to a cutoff date.
  crg-pinned =
    let
      unit = ec2OnX86.config.systemd.services.code-review-graph-install.serviceConfig;
      version = import ../crg-version.nix;
    in
    pkgs.runCommand "check-crg-pinned" { script = unit.ExecStart; } ''
      grep -qF 'uv tool install --force --exclude-newer' "$script" \
        || { echo "uv tool install has no --exclude-newer" >&2; exit 1; }
      grep -qF '"code-review-graph==${version}"' "$script" \
        || { echo "EC2 install does not use crg-version.nix (${version})" >&2; exit 1; }
      touch $out
    '';

  # C11: the workstation installs the same pinned code-review-graph, only
  # when the installed version differs, and does not hide failures.
  crg-activation-pinned =
    let
      script = self.homeConfigurations.orre.config.home.activation.uvTools.data;
    in
    pkgs.runCommand "check-crg-activation-pinned"
      {
        inherit script;
        passAsFile = [ "script" ];
      }
      ''
        grep -q 'code-review-graph==2.3.8' "$scriptPath" \
          || { echo "uvTools does not install code-review-graph==2.3.8" >&2; exit 1; }
        if grep -n '2>/dev/null || true' "$scriptPath" >&2; then
          echo "uvTools still hides install failures" >&2
          exit 1
        fi
        touch $out
      '';

  # C19: systemd does not expand %r, so pasta.service must read its
  # secrets from the %t (runtime dir) path sops-nix writes to.
  pasta-env-file-specifier =
    let
      envFile = self.homeConfigurations.orre.config.systemd.user.services.pasta.Service.EnvironmentFile;
    in
    pkgs.runCommand "check-pasta-env-file-specifier" { inherit envFile; } ''
      [ "$envFile" = "-%t/secrets/pasta-fetchers.env" ] || {
        echo "pasta.service EnvironmentFile is '$envFile', want -%t/secrets/pasta-fetchers.env" >&2
        exit 1
      }
      touch $out
    '';

  # C1: pasta-source-build takes a lock, so the daemon's pre-start and the
  # timer units (and manual runs) cannot build in the same checkout at
  # once. Builds the real script from the EC2 config retargeted to x86.
  pasta-build-locked =
    let
      pre = ec2OnX86.config.systemd.services.pasta-daemon.serviceConfig.ExecStartPre;
      script = if builtins.isList pre then builtins.head pre else pre;
    in
    pkgs.runCommand "check-pasta-build-locked" { inherit script; } ''
      f=$script
      grep -q 'flock 9' "$f" || { echo "pasta-source-build does not take a lock" >&2; exit 1; }
      grep -q '\.build\.lock' "$f" || { echo "no .build.lock file used" >&2; exit 1; }
      touch $out
    '';
}
