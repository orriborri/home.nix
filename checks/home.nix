{
  pkgs,
  lib,
  self,
  ec2OnX86,
  orreWithGateway,
  ...
}:
{
  # C8: DOCKER_HOST follows the user's runtime dir instead of uid 1000.
  docker-host-uid-agnostic =
    let
      inherit (self.homeConfigurations.orre.config.home.sessionVariables) DOCKER_HOST;
    in
    pkgs.runCommand "check-docker-host-uid-agnostic" { inherit DOCKER_HOST; } ''
      case "$DOCKER_HOST" in
        *'/run/user/'[0-9]*) echo "DOCKER_HOST hardcodes a uid: $DOCKER_HOST" >&2; exit 1 ;;
        *'$XDG_RUNTIME_DIR/podman/podman.sock') ;;
        *) echo "unexpected DOCKER_HOST: $DOCKER_HOST" >&2; exit 1 ;;
      esac
      touch $out
    '';

  # C8: the git SSH identity path on the headless hosts uses ssh's %i
  # (local uid) token, not the EC2 uid. Evaluates the aarch64 config's
  # rendered text only; nothing is built for aarch64.
  ssh-identity-uid-agnostic =
    let
      sshConfig =
        pkgs.writeText "ec2-ssh-config"
          self.nixosConfigurations.kirocrew-ec2.config.home-manager.users.orre.home.file.".ssh/config".text;
    in
    pkgs.runCommand "check-ssh-identity-uid-agnostic" { } ''
      if grep -n '/run/user/[0-9]' ${sshConfig} >&2; then
        echo "ssh config hardcodes a uid in /run/user" >&2
        exit 1
      fi
      grep -q 'IdentityFile /run/user/%i/secrets/git-ssh-key' ${sshConfig} \
        || { echo "git identity does not use /run/user/%i" >&2; exit 1; }
      touch $out
    '';

  # S14: no generated zsh file puts a cwd-relative directory on PATH.
  zsh-no-relative-path =
    let
      files = self.homeConfigurations.orre.config.home.file;
      zshText = lib.concatMapStringsSep "\n" (n: files.${n}.text) [
        ".zshenv"
        ".config/zsh/.zshenv"
        ".config/zsh/.zprofile"
        ".config/zsh/.zshrc"
      ];
    in
    pkgs.runCommand "check-zsh-no-relative-path"
      {
        inherit zshText;
        passAsFile = [ "zshText" ];
      }
      ''
        if grep -nE 'PATH="\./|PATH=\./|:\./[A-Za-z_]' "$zshTextPath" >&2; then
          echo "a zsh file puts a cwd-relative directory on PATH" >&2
          exit 1
        fi
        touch $out
      '';

  # C22: the one-off ~/ReadPeak migration (which could rmtree a real
  # directory on every switch) is gone.
  no-readpeak-migration =
    pkgs.runCommand "check-no-readpeak-migration"
      {
        present = lib.boolToString (
          self.homeConfigurations.orre.config.home.activation ? migrateReadPeakPaths
        );
      }
      ''
        [ "$present" = false ] || {
          echo "home.activation.migrateReadPeakPaths still exists" >&2
          exit 1
        }
        touch $out
      '';

  # C21: a failing clone or `crg register` during activation is reported,
  # not swallowed. Runs the real rendered scripts against a scratch HOME
  # with a broken remote and a failing code-review-graph.
  activation-reports-failures =
    let
      act = self.homeConfigurations.orre.config.home.activation;
    in
    pkgs.runCommand "check-activation-reports-failures"
      {
        clone = act.cloneRepos.data;
        register = act.crgRegisterRepos.data;
        passAsFile = [
          "clone"
          "register"
        ];
        nativeBuildInputs = [ pkgs.git ];
      }
      ''
        export HOME=$TMPDIR/home
        mkdir -p $HOME/.config/kirocrew $HOME/.local/bin $HOME/code/ok/.git
        cat > $HOME/.config/kirocrew/repos.toml <<'EOF'
        [[repos]]
        remote = "file:///nonexistent/broken.git"
        path = "code/broken/repo"

        [[repos]]
        remote = "file:///nonexistent/ok.git"
        path = "code/ok"
        EOF
        printf '#!/bin/sh\necho "crg exploded" >&2\nexit 3\n' > $HOME/.local/bin/code-review-graph
        chmod +x $HOME/.local/bin/code-review-graph

        bash "$clonePath" > clone.out 2> clone.err || true
        bash "$registerPath" > reg.out 2> reg.err || true
        cat clone.out clone.err reg.out reg.err

        grep -qi 'warning.*broken' clone.out clone.err \
          || { echo "failed clone was not reported" >&2; exit 1; }
        grep -qi 'warning.*register\|crg exploded' reg.out reg.err \
          || { echo "failed crg register was not reported" >&2; exit 1; }
        touch $out
      '';

  # C17: unit PATHs follow home.username instead of hardcoding orre.
  unit-path-follows-username =
    let
      other = orreWithGateway.extendModules {
        modules = [ { home.username = lib.mkForce "someone"; } ];
      };
      svc = other.config.systemd.user.services;
      envText = lib.concatStringsSep "\n" (
        svc.kirocrew.Service.Environment ++ svc.pasta.Service.Environment
      );
    in
    pkgs.runCommand "check-unit-path-follows-username"
      {
        inherit envText;
        passAsFile = [ "envText" ];
      }
      ''
        if grep -n 'per-user/orre' "$envTextPath" >&2; then
          echo "a unit PATH hardcodes per-user/orre" >&2
          exit 1
        fi
        [ "$(grep -c 'per-user/someone/bin' "$envTextPath")" = 2 ] \
          || { echo "both units should use per-user/<home.username>/bin" >&2; exit 1; }
        touch $out
      '';

  # C17: generated zsh files follow home.homeDirectory instead of
  # hardcoding /home/orre.
  zsh-follows-home-directory =
    let
      other = self.homeConfigurations.orre.extendModules {
        modules = [ { home.homeDirectory = lib.mkForce "/home/someone"; } ];
      };
      files = other.config.home.file;
      zshText = lib.concatMapStringsSep "\n" (n: files.${n}.text) [
        ".zshenv"
        ".config/zsh/.zshenv"
        ".config/zsh/.zprofile"
        ".config/zsh/.zshrc"
      ];
    in
    pkgs.runCommand "check-zsh-follows-home-directory"
      {
        inherit zshText;
        passAsFile = [ "zshText" ];
      }
      ''
        if grep -n '/home/orre' "$zshTextPath" >&2; then
          echo "a zsh file hardcodes /home/orre" >&2
          exit 1
        fi
        touch $out
      '';

  # T11: nothing patches the orphaned pipx kirocrew venv; the source
  # updater (kirocrew-source-build.nix) owns the tzdata pin.
  no-pipx-tzdata-activation =
    pkgs.runCommand "check-no-pipx-tzdata-activation"
      {
        present = lib.boolToString (orreWithGateway.config.home.activation ? kirocrewTzdata);
      }
      ''
        [ "$present" = false ] || {
          echo "home.activation.kirocrewTzdata still exists" >&2
          exit 1
        }
        touch $out
      '';

  # T14: variables already in home.sessionVariables are not repeated in
  # programs.zsh.sessionVariables (the zsh copy lands in .zshenv and would
  # silently win), and the effective values stay set.
  no-duplicate-session-vars =
    let
      cfg = self.homeConfigurations.orre.config;
      names = [
        "EDITOR"
        "VISUAL"
        "NPM_CONFIG_PREFIX"
        "FZF_DEFAULT_OPTS"
      ];
      dup = lib.filter (n: cfg.programs.zsh.sessionVariables ? ${n}) names;
      unset = lib.filter (n: !(cfg.home.sessionVariables ? ${n})) names;
    in
    pkgs.runCommand "check-no-duplicate-session-vars"
      {
        dup = lib.concatStringsSep " " dup;
        unset = lib.concatStringsSep " " unset;
      }
      ''
        [ -z "$dup" ] || { echo "repeated in programs.zsh.sessionVariables: $dup" >&2; exit 1; }
        [ -z "$unset" ] || { echo "missing from home.sessionVariables: $unset" >&2; exit 1; }
        touch $out
      '';

  # T15: zsh uses the vi insert keymap explicitly, and no variable
  # configures the zsh-vi-mode plugin (not installed).
  zsh-vi-keymap =
    let
      zsh = self.homeConfigurations.orre.config.programs.zsh;
    in
    pkgs.runCommand "check-zsh-vi-keymap"
      {
        keymap = if zsh.defaultKeymap == null then "unset" else zsh.defaultKeymap;
        zvm = lib.boolToString (zsh.sessionVariables ? ZVM_VI_INSERT_ESCAPE_BINDKEY);
      }
      ''
        [ "$keymap" = viins ] || { echo "programs.zsh.defaultKeymap is $keymap, want viins" >&2; exit 1; }
        [ "$zvm" = false ] || { echo "ZVM_VI_INSERT_ESCAPE_BINDKEY is set but zsh-vi-mode is not installed" >&2; exit 1; }
        touch $out
      '';

  # O8: the headless EC2 home has no gpg-agent with a GUI pinentry; the
  # workstation keeps it.
  gpg-agent-headless =
    let
      ec2 = ec2OnX86.config.home-manager.users.orre.services.gpg-agent.enable;
      ws = self.homeConfigurations.orre.config.services.gpg-agent.enable;
    in
    pkgs.runCommand "check-gpg-agent-headless"
      {
        ec2 = lib.boolToString ec2;
        ws = lib.boolToString ws;
      }
      ''
        [ "$ec2" = false ] || { echo "gpg-agent is enabled on the headless EC2 home" >&2; exit 1; }
        [ "$ws" = true ] || { echo "gpg-agent is disabled on the workstation" >&2; exit 1; }
        touch $out
      '';

  # Home Manager installs the profile with `nix profile add`, not the
  # deprecated `install` alias Nix warns about (nix-profile-add.nix),
  # and the step is still Home Manager's own script.
  hm-nix-profile-add =
    pkgs.runCommand "check-hm-nix-profile-add"
      {
        script = self.homeConfigurations.orre.config.home.activation.installPackages.data;
        passAsFile = [ "script" ];
      }
      ''
        grep -q 'profile add' "$scriptPath" \
          || { echo "installPackages does not run nix profile add:" >&2; cat "$scriptPath" >&2; exit 1; }
        if grep -q 'profile install' "$scriptPath"; then
          echo "installPackages still runs nix profile install" >&2; exit 1
        fi
        grep -q "nixProfileRemove 'home-manager-path'" "$scriptPath" \
          || { echo "installPackages is no longer Home Manager's script:" >&2; cat "$scriptPath" >&2; exit 1; }
        touch $out
      '';

  # T13: no zsh alias points at a binary that is not installed or at
  # itself, and git's `visual` alias does not need gitk.
  no-dead-aliases =
    let
      cfg = self.homeConfigurations.orre.config;
      aliases = cfg.programs.zsh.shellAliases;
      dead = lib.filter (n: aliases ? ${n}) [
        "k"
        "ssh"
        "ssh-add"
        "scp"
        "nm"
      ];
    in
    pkgs.runCommand "check-no-dead-aliases"
      {
        dead = lib.concatStringsSep " " dead;
        gitVisual = cfg.programs.git.settings.alias.visual or "unset";
      }
      ''
        [ -z "$dead" ] || {
          echo "zsh aliases to missing or identical commands: $dead" >&2
          exit 1
        }
        [ "$gitVisual" = unset ] || {
          echo "git alias visual still set to $gitVisual (gitk is not installed)" >&2
          exit 1
        }
        touch $out
      '';

  # S16: no SSH agent is forwarded to the agent host by default; use
  # `ssh -A kirocrew` when needed.
  ssh-no-agent-forwarding =
    let
      sshConfig =
        pkgs.writeText "orre-ssh-config"
          self.homeConfigurations.orre.config.home.file.".ssh/config".text;
    in
    pkgs.runCommand "check-ssh-no-agent-forwarding" { } ''
      if grep -n 'ForwardAgent' ${sshConfig} >&2; then
        echo "ssh config forwards the agent by default" >&2
        exit 1
      fi
      grep -q '^Host kirocrew$' ${sshConfig} \
        || { echo "sanity: Host kirocrew block missing" >&2; exit 1; }
      touch $out
    '';

  # C20: repo cloning and crg registration only run where kirocrew is
  # enabled (not on the devcontainer or darwin profiles).
  clone-activation-gated =
    let
      has =
        name: profile:
        lib.boolToString (self.homeConfigurations.${profile}.config.home.activation ? ${name});
    in
    pkgs.runCommand "check-clone-activation-gated"
      {
        devClone = has "cloneRepos" "devcontainer";
        devRegister = has "crgRegisterRepos" "devcontainer";
        darwinClone = has "cloneRepos" "orre@darwin";
        orreClone = has "cloneRepos" "orre";
        orreRegister = has "crgRegisterRepos" "orre";
      }
      ''
        [ "$devClone$devRegister$darwinClone" = falsefalsefalse ] \
          || { echo "clones still run where kirocrew is disabled: devcontainer clone=$devClone register=$devRegister, darwin clone=$darwinClone" >&2; exit 1; }
        [ "$orreClone$orreRegister" = truetrue ] \
          || { echo "orre lost its clone or register step: clone=$orreClone register=$orreRegister" >&2; exit 1; }
        touch $out
      '';

  # C31: activation has no ssh on PATH, so `git clone git@...` died with
  # "cannot run ssh". The clone step must put openssh on the child's PATH.
  clone-activation-has-ssh =
    pkgs.runCommand "check-clone-activation-has-ssh"
      {
        text = self.homeConfigurations.orre.config.home.activation.cloneRepos.data;
        ssh = "${pkgs.openssh}/bin";
        passAsFile = [ "text" ];
      }
      ''
        grep -qF "PATH=/usr/bin:$ssh:" "$textPath" \
          || { echo "cloneRepos must put system ssh (/usr/bin) before $ssh on PATH: nix openssh rejects Fedora's crypto-policies config" >&2; exit 1; }
        touch $out
      '';

  # T12: nothing reads KIROCREW_ROLE from the session environment; the
  # activation scripts take config.kirocrew.role directly.
  no-role-session-variable =
    pkgs.runCommand "check-no-role-session-variable"
      {
        present = lib.boolToString (
          self.homeConfigurations.orre.config.home.sessionVariables ? KIROCREW_ROLE
        );
      }
      ''
        [ "$present" = false ] || {
          echo "home.sessionVariables.KIROCREW_ROLE still exists" >&2
          exit 1
        }
        touch $out
      '';

  # T17: `htop` is an alias for btm, so the real htop is not installed or
  # configured on top of it.
  htop-is-btm =
    let
      cfg = self.homeConfigurations.orre.config;
    in
    pkgs.runCommand "check-htop-is-btm"
      {
        htopEnabled = lib.boolToString cfg.programs.htop.enable;
        alias = cfg.programs.zsh.shellAliases.htop or "unset";
      }
      ''
        [ "$htopEnabled" = false ] || { echo "programs.htop is still enabled" >&2; exit 1; }
        [ "$alias" = btm ] || { echo "htop alias is '$alias', want btm" >&2; exit 1; }
        touch $out
      '';

  # btop (disk/net/process I/O view) and atop (rewindable history) are
  # installed alongside btm.
  monitors-installed =
    let
      names = map (p: p.pname or "") self.homeConfigurations.orre.config.home.packages;
    in
    pkgs.runCommand "check-monitors-installed" { names = lib.concatStringsSep " " names; } ''
      for want in btop atop; do
        case " $names " in *" $want "*) ;; *) echo "$want not in home.packages" >&2; exit 1 ;; esac
      done
      touch $out
    '';

  # C28: no zsh setting that a later part of .zshrc overrides (atuin owns
  # Ctrl-R, the tty eats Ctrl-S, starship sets the continuation prompt).
  zsh-no-dead-settings =
    let
      files = self.homeConfigurations.orre.config.home.file;
      zshText = lib.concatMapStringsSep "\n" (n: files.${n}.text) [
        ".zshenv"
        ".config/zsh/.zshenv"
        ".config/zsh/.zprofile"
        ".config/zsh/.zshrc"
      ];
    in
    pkgs.runCommand "check-zsh-no-dead-settings"
      {
        inherit zshText;
        passAsFile = [ "zshText" ];
      }
      ''
        fail=0
        grep -n "bindkey '^[RS]'" "$zshTextPath" >&2 && fail=1
        grep -n 'export PS2=' "$zshTextPath" >&2 && fail=1
        grep -n 'Ctrl-S' "$zshTextPath" >&2 && fail=1
        grep -q 'atuin init zsh' "$zshTextPath" \
          || { echo "sanity: atuin init missing, Ctrl-R would be unbound" >&2; fail=1; }
        [ "$fail" = 0 ] || { echo "dead zsh settings present" >&2; exit 1; }
        touch $out
      '';
}
