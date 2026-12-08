{
  pkgs,
  lib,
  self,
  ec2OnX86,
  ...
}:
{
  # O1: the EC2 journal is capped so logs cannot fill the fixed 79G root.
  ec2-journald-cap =
    let
      cap = ec2OnX86.config.services.journald.settings.Journal.SystemMaxUse or "unset";
    in
    pkgs.runCommand "check-ec2-journald-cap" { inherit cap; } ''
      [ "$cap" = 1G ] || { echo "journald SystemMaxUse is $cap, want 1G" >&2; exit 1; }
      touch $out
    '';

  # O1: a daily timer fails when the EC2 root is more than 85% full, so
  # a filling disk shows up in `systemctl list-units --failed`.
  ec2-disk-check =
    let
      cfg = ec2OnX86.config;
      timer = cfg.systemd.timers.kirocrew-disk-check.timerConfig or null;
      exec = cfg.systemd.services.kirocrew-disk-check.serviceConfig.ExecStart or "";
    in
    pkgs.runCommand "check-ec2-disk-check"
      {
        calendar = if timer == null then "missing" else timer.OnCalendar or "unset";
        inherit exec;
      }
      ''
        [ "$calendar" = daily ] || { echo "kirocrew-disk-check timer OnCalendar is $calendar, want daily" >&2; exit 1; }
        set -- $exec
        bin=$1
        [ -x "$bin" ] || { echo "no disk-check executable in ExecStart: $exec" >&2; exit 1; }
        "$bin" "$TMPDIR" 100 || { echo "disk check failed below the threshold" >&2; exit 1; }
        if "$bin" "$TMPDIR" -1; then
          echo "disk check passed although usage exceeds the threshold" >&2
          exit 1
        fi
        touch $out
      '';

  # O4: the EC2 config does not re-declare /tmp; NixOS stage 2 already
  # runs `install -m 01777 -d /tmp` (stage-2-init.sh), so the rule is a
  # no-op.
  ec2-no-tmp-tmpfiles-rule =
    let
      rules = ec2OnX86.config.systemd.tmpfiles.rules;
      tmp = lib.filter (r: builtins.match "d /tmp .*" r != null) rules;
    in
    pkgs.runCommand "check-ec2-no-tmp-tmpfiles-rule" { tmp = lib.concatStringsSep "; " tmp; } ''
      [ -z "$tmp" ] || { echo "redundant /tmp tmpfiles rule: $tmp" >&2; exit 1; }
      touch $out
    '';

  # S12: the EC2 firewall opens no inbound TCP port. SSM's
  # AWS-StartSSHSession connects to sshd over loopback, which the NixOS
  # firewall always accepts, so port 22 need not be open.
  ec2-firewall-no-inbound-tcp =
    let
      ports = self.nixosConfigurations.kirocrew-ec2.config.networking.firewall.allowedTCPPorts;
    in
    pkgs.runCommand "check-ec2-firewall-no-inbound-tcp" { ports = toString ports; } ''
      [ -z "$ports" ] || { echo "EC2 firewall allows TCP ports: $ports" >&2; exit 1; }
      touch $out
    '';

  # F1: VM test of the Claude Remote Control sandbox: proxy allowlist,
  # no direct egress, no IMDS, no git push, inactive until login.
  claude-remote-sandbox = import ../nixos/tests/claude-remote.nix { inherit pkgs; };

  # F1: one allowlisting HTTPS proxy on loopback. Default-deny host
  # filter (anchored ERE per host), CONNECT to 443 only, loopback
  # clients only. IMDS is not listed, so default-deny refuses it.
  ec2-claude-egress-proxy =
    let
      unit = ec2OnX86.config.systemd.services.tinyproxy or { };
    in
    pkgs.runCommand "check-ec2-claude-egress-proxy"
      {
        execStart = unit.serviceConfig.ExecStart or "";
      }
      ''
        fail() { echo "egress proxy: $*" >&2; exit 1; }
        [ -n "$execStart" ] || fail "services.tinyproxy is not enabled"
        conf=''${execStart##* -c }
        [ -f "$conf" ] || fail "no tinyproxy.conf in ExecStart: $execStart"
        for line in 'Listen 127.0.0.1' 'Port 8888' 'Allow 127.0.0.1' \
          'ConnectPort 443' 'FilterType ere' 'FilterDefaultDeny yes'; do
          grep -qxF "$line" "$conf" || fail "tinyproxy.conf lacks '$line'"
        done
        filter=$(sed -n 's/^Filter "\(.*\)"$/\1/p' "$conf")
        [ -f "$filter" ] || fail "no Filter file in tinyproxy.conf"
        for h in api.anthropic.com claude.ai claude.com platform.claude.com \
          registry.npmjs.org pypi.org files.pythonhosted.org crates.io \
          index.crates.io static.crates.io github.com codeload.github.com \
          objects.githubusercontent.com cache.nixos.org channels.nixos.org \
          releases.nixos.org tarballs.nixos.org gitlab.com api.linear.app \
          docs.aws.amazon.com; do
          want="^$(printf '%s' "$h" | sed 's/\./\\./g')\$"
          grep -qxF "$want" "$filter" || fail "filter lacks $want"
        done
        ! grep -q '169' "$filter" || fail "filter admits IMDS"
        [ "$(grep -c . "$filter")" = 20 ] || fail "filter has entries beyond the 20 allowed hosts"
        touch $out
      '';

  # F1: nix-daemon (and every build it forks) can reach only loopback;
  # its fetches and substitutions go through the egress proxy.
  ec2-nix-daemon-egress =
    let
      unit = self.nixosConfigurations.kirocrew-ec2.config.systemd.services.nix-daemon;
    in
    pkgs.runCommand "check-ec2-nix-daemon-egress"
      {
        deny = toString (unit.serviceConfig.IPAddressDeny or "");
        allow = toString (unit.serviceConfig.IPAddressAllow or "");
        httpsProxy = unit.environment.https_proxy or "";
        httpProxy = unit.environment.http_proxy or "";
      }
      ''
        fail() { echo "nix-daemon egress: $*" >&2; exit 1; }
        [ "$deny" = any ] || fail "IPAddressDeny is '$deny', want any"
        [ "$allow" = localhost ] || fail "IPAddressAllow is '$allow', want localhost"
        [ "$httpsProxy" = http://127.0.0.1:8888 ] || fail "https_proxy is '$httpsProxy'"
        [ "$httpProxy" = http://127.0.0.1:8888 ] || fail "http_proxy is '$httpProxy'"
        touch $out
      '';

  # F1: the claude-remote uid exists, owns only its own home, is not
  # trusted by nix, owns only its GitLab token among the sops secrets,
  # reads the code tree through code-writers, and its git config sends
  # GitLab URLs over HTTPS with that token.
  ec2-claude-remote-uid =
    let
      cfg = ec2OnX86.config;
      u = cfg.users.users.claude-remote or { };
      ownedSecrets = lib.attrNames (
        lib.filterAttrs (_: v: (v.owner or "root") == "claude-remote") cfg.sops.secrets
      );
      gitconfig = cfg.environment.etc."claude-remote/gitconfig".source or "";
      instructions = cfg.environment.etc."claude-remote/CLAUDE.md".source or "";
      mcpConfig = cfg.environment.etc."claude-remote/mcp.json".source or "";
      skills = cfg.environment.etc."claude-remote/skills".source or "";
      tmpfiles = lib.concatStringsSep "\n" cfg.systemd.tmpfiles.rules;
    in
    pkgs.runCommand "check-ec2-claude-remote-uid"
      {
        inherit
          gitconfig
          instructions
          mcpConfig
          skills
          tmpfiles
          ;
        home = u.home or "";
        isSystem = lib.boolToString (u.isSystemUser or false);
        group = u.group or "";
        trusted = toString cfg.nix.settings.trusted-users;
        owned = toString ownedSecrets;
        extraGroups = toString (u.extraGroups or [ ]);
      }
      ''
        fail() { echo "claude-remote uid: $*" >&2; exit 1; }
        [ "$home" = /var/lib/claude-remote ] || fail "home is '$home'"
        [ "$isSystem" = true ] || fail "not a system user"
        [ "$group" = claude-remote ] || fail "group is '$group'"
        [ "$extraGroups" = code-writers ] || fail "extraGroups is '$extraGroups', want code-writers"
        [ "$trusted" = root ] || fail "nix trusted-users is '$trusted', want root"
        [ "$owned" = "claude-remote-gitlab-token claude-remote-linear-api-key" ] \
          || fail "owns sops secrets '$owned', want only the GitLab token and the Linear key"
        echo "$tmpfiles" | grep -qx 'd /var/lib/claude-remote 0700 claude-remote claude-remote -' \
          || fail "tmpfiles lacks the 0700 home"
        echo "$tmpfiles" | grep -qx 'd /var/lib/claude-remote/workspace 0700 claude-remote claude-remote -' \
          || fail "tmpfiles lacks the workspace"
        [ -f "$gitconfig" ] || fail "no git config"
        grep -qF 'url "https://gitlab.com/"' "$gitconfig" || fail "gitconfig lacks the https rewrite"
        grep -qF 'insteadOf = git@gitlab.com:' "$gitconfig" || fail "gitconfig does not rewrite git@gitlab.com:"
        grep -qF 'credential "https://gitlab.com"' "$gitconfig" || fail "gitconfig lacks the gitlab.com credential helper"
        ! grep -q 'pushInsteadOf\|sshCommand' "$gitconfig" || fail "gitconfig still has a push block or ssh command"
        [ -f "$instructions" ] || fail "no CLAUDE.md for the uid"
        # MRs target the repo's default branch (mononode: master).
        ! grep -qF 'target_branch=main' "$instructions" || fail "CLAUDE.md hard-codes target_branch=main"
        grep -qF 'target_branch="$default_branch"' "$instructions" || fail "CLAUDE.md lacks the default-branch MR target"
        echo "$tmpfiles" | grep -qx 'L+ /var/lib/claude-remote/.claude/CLAUDE.md - - - - /etc/claude-remote/CLAUDE.md' \
          || fail "CLAUDE.md is not linked into the uid's ~/.claude"
        echo "$tmpfiles" | grep -qx 'L+ /var/lib/claude-remote/.claude/skills - - - - /var/lib/claude-remote-skills' \
          || fail "skills are not linked into the uid's ~/.claude"
        echo "$tmpfiles" | grep -qx 'L /var/lib/claude-remote-skills - - - - /etc/claude-remote/skills' \
          || fail "the skills directory does not start as the store skills"
        [ -d "$skills" ] || fail "no /etc/claude-remote/skills"
        for s in engineering/tdd engineering/code-review engineering/retro; do
          [ "$(readlink "$skills/''${s#*/}")" = "/var/lib/code/mattpocock-skills/skills/$s" ] \
            || fail "skill ''${s#*/} links to '$(readlink "$skills/''${s#*/}")'"
        done
        # Our own skills ship from the store (agent-pipeline issue 06 on).
        at="$skills/analyze-ticket/SKILL.md"
        [ -f "$at" ] || fail "no analyze-ticket skill"
        grep -qx 'name: analyze-ticket' "$at" || fail "analyze-ticket: frontmatter name"
        grep -qx 'disable-model-invocation: true' "$at" || fail "analyze-ticket: should be user-invoked"
        for w in 'ticket.md' 'LINEAR_API_KEY' 'branchName' 'cross_repo_search_tool' 'get_impact_radius_tool' '/var/lib/code/readpeak' \
          '## Acceptance criteria' '## Affected' '## Evidence' 'gitBranchName'; do
          grep -qF "$w" "$at" || fail "analyze-ticket lacks '$w'"
        done
        # A '!' glob on the command line triggers a permission prompt
        # per search; ripgreprc carries --hidden and the .git exclude.
        grep -qF "rg -n -F '<literal>' /var/lib/code/readpeak" "$at" || fail "analyze-ticket: rg command"
        ! grep -qF "'!" "$at" || fail "analyze-ticket: rg command has a '!' glob"
        it="$skills/implement-ticket/SKILL.md"
        [ -f "$it" ] || fail "no implement-ticket skill"
        grep -qx 'name: implement-ticket' "$it" || fail "implement-ticket: frontmatter name"
        grep -qx 'disable-model-invocation: true' "$it" || fail "implement-ticket: should be user-invoked"
        for w in '### Red' '### Green' '### Refactor' '### Review' 'simplest' \
          '## 6. Push and open the MR' 'gitBranchName' 'Fixes <TICKET>' '## MRs'; do
          grep -qF "$w" "$it" || fail "implement-ticket lacks '$w'"
        done
        [ -f "$mcpConfig" ] || fail "no /etc/claude-remote/mcp.json"
        [ "$(${pkgs.jq}/bin/jq -r '.mcpServers."code-review-graph".url' "$mcpConfig")" = http://127.0.0.1:5555/mcp ] \
          || fail "mcp.json does not point code-review-graph at http://127.0.0.1:5555/mcp"
        touch $out
      '';

  # F1: the claude-remote unit runs as its own uid, can reach only the
  # loopback proxy, stays inactive until the human has logged in, and
  # sets no variable that would disable Remote Control.
  ec2-claude-remote-unit =
    let
      unit = ec2OnX86.config.systemd.services.claude-remote or { };
      sc = unit.serviceConfig or { };
      env = unit.environment or { };
    in
    pkgs.runCommand "check-ec2-claude-remote-unit"
      {
        user = sc.User or "";
        group = sc.Group or "";
        deny = toString (sc.IPAddressDeny or "");
        allow = toString (sc.IPAddressAllow or "");
        noNewPrivs = lib.boolToString (sc.NoNewPrivileges or false);
        protectSystem = toString (sc.ProtectSystem or "");
        rw = toString (sc.ReadWritePaths or "");
        unset = toString (sc.UnsetEnvironment or "");
        restart = sc.Restart or "";
        execStart = sc.ExecStart or "";
        cond = toString (unit.unitConfig.ConditionPathExists or "");
        wantedBy = toString (unit.wantedBy or "");
        after = toString (unit.after or "");
        httpsProxy = env.HTTPS_PROXY or "";
        httpProxy = env.HTTP_PROXY or "";
        noProxy = env.NO_PROXY or "";
        ripgrepConfig = env.RIPGREP_CONFIG_PATH or "";
        unitPath = toString (map lib.getName (unit.path or [ ]));
        gitConfig = env.GIT_CONFIG_GLOBAL or "";
        envFile = toString (sc.EnvironmentFile or "");
        home = env.HOME or "";
        envNames = toString (builtins.attrNames env);
      }
      ''
        fail() { echo "claude-remote unit: $*" >&2; exit 1; }
        [ "$user" = claude-remote ] || fail "User is '$user'"
        [ "$group" = claude-remote ] || fail "Group is '$group'"
        [ "$deny" = any ] || fail "IPAddressDeny is '$deny', want any"
        [ "$allow" = localhost ] || fail "IPAddressAllow is '$allow', want localhost"
        [ "$noNewPrivs" = true ] || fail "shared hardening is not applied"
        [ "$protectSystem" = strict ] || fail "ProtectSystem is '$protectSystem'"
        [ "$rw" = /var/lib/claude-remote ] || fail "ReadWritePaths is '$rw'"
        case "$unset" in *ANTHROPIC_API_KEY*ANTHROPIC_AUTH_TOKEN*) ;; *) fail "UnsetEnvironment is '$unset'" ;; esac
        [ "$restart" = always ] || fail "Restart is '$restart'"
        case "$execStart" in */bin/claude\ remote-control\ --name\ kirocrew\ --spawn\ same-dir) ;; *) fail "ExecStart is '$execStart'" ;; esac
        [ "$cond" = /var/lib/claude-remote/.claude/.credentials.json ] || fail "ConditionPathExists is '$cond'"
        [ "$wantedBy" = multi-user.target ] || fail "wantedBy is '$wantedBy'"
        case " $after " in *" tinyproxy.service "*) ;; *) fail "not ordered after tinyproxy: '$after'" ;; esac
        [ "$httpsProxy" = http://127.0.0.1:8888 ] || fail "HTTPS_PROXY is '$httpsProxy'"
        [ "$httpProxy" = http://127.0.0.1:8888 ] || fail "HTTP_PROXY is '$httpProxy'"
        [ "$noProxy" = 127.0.0.1,localhost ] || fail "NO_PROXY is '$noProxy', want 127.0.0.1,localhost (the crg MCP server)"
        [ "$ripgrepConfig" = /etc/claude-remote/ripgreprc ] || fail "RIPGREP_CONFIG_PATH is '$ripgrepConfig'"
        case " $unitPath " in *" curl "*) ;; *) fail "curl not on the unit's path: '$unitPath'" ;; esac
        [ "$gitConfig" = /etc/claude-remote/gitconfig ] || fail "GIT_CONFIG_GLOBAL is '$gitConfig'"
        [ "$envFile" = "-/var/lib/claude-remote/secrets/gitlab.env -/var/lib/claude-remote/secrets/linear.env" ] \
          || fail "EnvironmentFile is '$envFile'"
        [ "$home" = /var/lib/claude-remote ] || fail "HOME is '$home'"
        case " $envNames " in
          *CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC* | *DISABLE_GROWTHBOOK*) fail "sets a variable that disables Remote Control: $envNames" ;;
        esac
        touch $out
      '';

  # The repo-sync script builds (writeShellApplication runs shellcheck).
  ec2-repo-sync-script = ec2OnX86.config.systemd.units."repo-sync.service".unit;

  # agent-pipeline 02: the crg MCP server for claude-remote listens on
  # loopback only, runs as kirocrew, and exposes no tool that writes a
  # graph, a wiki or source files.
  ec2-crg-mcp-readonly =
    let
      unit = ec2OnX86.config.systemd.services.code-review-graph-mcp or { };
      sc = unit.serviceConfig or { };
    in
    pkgs.runCommand "check-ec2-crg-mcp-readonly"
      {
        user = sc.User or "";
        execStart = sc.ExecStart or "";
        requires = toString (unit.requires or [ ]);
        wantedBy = toString (unit.wantedBy or [ ]);
      }
      ''
        fail() { echo "code-review-graph-mcp: $*" >&2; exit 1; }
        [ "$user" = kirocrew ] || fail "User is '$user'"
        case "$execStart" in *"/code-review-graph serve --http --host 127.0.0.1 --port 5555 --tools "*) ;; *) fail "ExecStart is '$execStart'" ;; esac
        tools=''${execStart##* --tools }
        for t in cross_repo_search_tool get_impact_radius_tool query_graph_tool semantic_search_nodes_tool; do
          case ",$tools," in *",$t,"*) ;; *) fail "tool $t missing from '$tools'" ;; esac
        done
        for t in build_or_update_graph_tool run_postprocess_tool embed_graph_tool apply_refactor_tool refactor_tool generate_wiki_tool; do
          case ",$tools," in *",$t,"*) fail "writing tool $t is exposed" ;; esac
        done
        case " $requires " in *" code-review-graph-install.service "*) ;; *) fail "does not require the install unit: '$requires'" ;; esac
        [ "$wantedBy" = multi-user.target ] || fail "wantedBy is '$wantedBy'"
        touch $out
      '';

  kirocrew-ec2-sops = pkgs.writeText "kirocrew-ec2-sops" ec2OnX86.config.system.activationScripts.setupSecrets.text;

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

  # The launch-ec2 package and the vault-sync / pinned-repo scripts are
  # tested in Python; run those suites on every check.
  python-tests =
    pkgs.runCommand "check-python-tests"
      {
        nativeBuildInputs = [
          pkgs.python3
          pkgs.git
        ];
      }
      ''
        export HOME=$TMPDIR PYTHONDONTWRITEBYTECODE=1
        # The vault-sync tests commit; the sandbox has no git identity.
        export GIT_AUTHOR_NAME=check GIT_AUTHOR_EMAIL=check@localhost
        export GIT_COMMITTER_NAME=check GIT_COMMITTER_EMAIL=check@localhost
        cp -r ${../nixos} nixos && chmod -R u+w nixos
        cd nixos && python3 -m unittest discover -s tests
        touch $out
      '';
}
