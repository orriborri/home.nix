{
  pkgs,
  lib,
  self,
  ...
}:
{
  # T9: tracked junk stays out of the repo, and caches and logs stay
  # ignored in every clone, not only where a global ignore covers them.
  repo-hygiene = pkgs.runCommand "check-repo-hygiene" { } ''
    cd ${self}
    fail=0
    for p in \
      nixos/users_approved.tsv \
      nixos/old-field-map-redshift.json \
      nixos/old-table-map-redshift.json \
      nixos/global-bundle.pem \
      'activate-window-by-title@lucaswerkmeister.de' \
      .claude/settings.local.json; do
      if [ -e "$p" ] || [ -L "$p" ]; then
        echo "tracked junk: $p" >&2
        fail=1
      fi
    done
    for pat in .pytest_cache/ .ruff_cache/ '*.log' logs/ .code-review-graph/ 'nixos/~/'; do
      if ! grep -qxF "$pat" .gitignore; then
        echo ".gitignore lacks: $pat" >&2
        fail=1
      fi
    done
    [ "$fail" = 0 ]
    touch $out
  '';

  # T3: every root input is used by something in this flake.
  no-dead-inputs = pkgs.runCommand "check-no-dead-inputs" { nativeBuildInputs = [ pkgs.jq ]; } ''
    dead=$(jq -r '.nodes.root.inputs | keys[] | select(. == "nixgl" or . == "flake-utils")' ${self}/flake.lock)
    if [ -n "$dead" ]; then
      echo "dead flake inputs: $dead" >&2
      exit 1
    fi
    touch $out
  '';

  # T7: the nodejs overlay had no consumer; keep it and its docs gone.
  no-unused-overlay = pkgs.runCommand "check-no-unused-overlay" { } ''
    cd ${self}
    fail=0
    if [ -e overlays/nodejs.nix ]; then
      echo "overlays/nodejs.nix still exists" >&2
      fail=1
    fi
    if grep -n 'home-nix\.overlays\|overlays/nodejs' README.md FLAKES.md AGENTS.md >&2; then
      fail=1
    fi
    [ "$fail" = 0 ]
    touch $out
  '';

  # O10: the `nix flake check` gate also runs in CI (the pre-push hook is
  # per clone), and the workflow files lint clean.
  github-workflows =
    let
      dir = ../.github/workflows;
    in
    pkgs.runCommand "check-github-workflows"
      {
        nativeBuildInputs = [ pkgs.actionlint ];
        present = lib.boolToString (builtins.pathExists dir);
        src = if builtins.pathExists dir then dir else null;
      }
      ''
        [ "$present" = true ] || { echo ".github/workflows is missing" >&2; exit 1; }
        grep -rq 'nix flake check' "$src" || { echo "no workflow runs nix flake check" >&2; exit 1; }
        actionlint "$src"/*.yml
        touch $out
      '';

  # O11: one mechanism bumps nixpkgs-stable (update.sh bump_stable_channel);
  # renovate.json keeps only the nix manager and lockfile maintenance.
  renovate-single-bump-mechanism =
    let
      cfg = builtins.fromJSON (builtins.readFile ../renovate.json);
    in
    pkgs.runCommand "check-renovate-single-bump-mechanism"
      {
        regex = lib.boolToString (cfg ? regexManagers);
        nix = lib.boolToString (cfg.nix.enabled or false);
        lock = lib.boolToString (cfg.lockFileMaintenance.enabled or false);
      }
      ''
        [ "$regex" = false ] || { echo "renovate.json still has regexManagers" >&2; exit 1; }
        [ "$nix" = true ] && [ "$lock" = true ] || { echo "renovate.json lost the nix manager or lockFileMaintenance" >&2; exit 1; }
        touch $out
      '';

  # C26: update.sh reaches `home-manager switch` on a host without flatpak
  # (a failing `command -v` inside an assignment is fatal under set -e).
  # Runs the script against stub commands in a scratch dir.
  update-sh-no-flatpak =
    pkgs.runCommand "check-update-sh-no-flatpak"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
        ];
      }
      ''
        mkdir -p "$TMPDIR/repo" "$TMPDIR/bin"
        cp ${../update.sh} "$TMPDIR/repo/update.sh"
        mkdir -p "$TMPDIR/repo/config"
        cp ${../config/host-profiles} "$TMPDIR/repo/config/host-profiles"
        printf '#!/bin/sh\necho workTop\n' > "$TMPDIR/bin/hostname"
        chmod +x "$TMPDIR/bin/hostname"
        for c in home-manager nix-collect-garbage nix; do
          printf '#!/bin/sh\necho "stub %s $*"\n' "$c" > "$TMPDIR/bin/$c"
          chmod +x "$TMPDIR/bin/$c"
        done
        result=$(PATH="$TMPDIR/bin:${pkgs.coreutils}/bin:${pkgs.gnugrep}/bin:${pkgs.bash}/bin" \
          bash "$TMPDIR/repo/update.sh" 2>&1) || { echo "update.sh failed without flatpak:" >&2; echo "$result" >&2; exit 1; }
        echo "$result" | grep -q 'stub home-manager switch' \
          || { echo "update.sh did not reach home-manager switch:" >&2; echo "$result" >&2; exit 1; }
        touch $out
      '';

  # C27: the stable-channel bump ignores a nixos-YY.MM branch until its
  # YY.MM release tag exists (the branch appears as a beta weeks earlier).
  # Runs `update.sh --update` against stub git/date/nix in a scratch dir.
  update-sh-stable-channel-release =
    pkgs.runCommand "check-update-sh-stable-channel-release"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.gnused
        ];
      }
      ''
        mkdir -p "$TMPDIR/repo" "$TMPDIR/bin"
        cp ${../update.sh} "$TMPDIR/repo/update.sh"
        mkdir -p "$TMPDIR/repo/config"
        cp ${../config/host-profiles} "$TMPDIR/repo/config/host-profiles"
        printf '#!/bin/sh\necho workTop\n' > "$TMPDIR/bin/hostname"
        chmod +x "$TMPDIR/bin/hostname"
        printf 'x = { nixpkgs-stable.url = "github:NixOS/nixpkgs/nixos-25.11"; };\n' > "$TMPDIR/repo/flake.nix"
        cat > "$TMPDIR/bin/git" <<'EOS'
        #!/bin/sh
        case "$*" in
          *--heads*) printf 'a\trefs/heads/nixos-25.11\na\trefs/heads/nixos-26.05\na\trefs/heads/nixos-26.11\n' ;;
          *--tags*) printf 'a\trefs/tags/25.11\na\trefs/tags/26.05\na\trefs/tags/26.05-beta\na\trefs/tags/26.11-pre\n' ;;
        esac
        EOS
        printf '#!/bin/sh\necho 2611\n' > "$TMPDIR/bin/date"
        for c in nix home-manager nix-collect-garbage; do
          printf '#!/bin/sh\n' > "$TMPDIR/bin/$c"
        done
        chmod +x "$TMPDIR"/bin/*
        PATH="$TMPDIR/bin:$PATH" bash "$TMPDIR/repo/update.sh" --update > "$TMPDIR/log" 2>&1 \
          || { echo "update.sh --update failed:" >&2; cat "$TMPDIR/log" >&2; exit 1; }
        grep -q 'nixos-26.05' "$TMPDIR/repo/flake.nix" \
          || { echo "stable channel was not bumped to the released 26.05:" >&2; cat "$TMPDIR/repo/flake.nix" "$TMPDIR/log" >&2; exit 1; }
        touch $out
      '';

  # update.sh asks about installed Flatpak apps that flatpak-packages.txt
  # does not list: yes appends the app, no uninstalls it from every
  # installation that has it. Without a terminal it asks and removes
  # nothing. Runs the script against a stub flatpak in a scratch dir.
  update-sh-flatpak-prune =
    pkgs.runCommand "check-update-sh-flatpak-prune"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.gnused
          pkgs.util-linux
        ];
      }
      ''
        mkdir -p "$TMPDIR/repo" "$TMPDIR/bin"
        cp ${../update.sh} "$TMPDIR/repo/update.sh"
        mkdir -p "$TMPDIR/repo/config"
        cp ${../config/host-profiles} "$TMPDIR/repo/config/host-profiles"
        printf '#!/bin/sh\necho workTop\n' > "$TMPDIR/bin/hostname"
        chmod +x "$TMPDIR/bin/hostname"
        printf '# Apps\norg.example.Wanted\n' > "$TMPDIR/repo/flatpak-packages.txt"
        cp "$TMPDIR/repo/flatpak-packages.txt" "$TMPDIR/before"
        cat > "$TMPDIR/bin/flatpak" <<'EOS'
        #!/bin/sh
        case "$1" in
          list) printf 'org.example.Wanted\tuser\norg.example.Drop\tsystem\norg.example.Drop\tuser\norg.example.Keep\tuser\n' ;;
          uninstall) echo "$*" >> "$LOG" ;;
        esac
        EOS
        for c in home-manager nix-collect-garbage nix; do
          printf '#!/bin/sh\n' > "$TMPDIR/bin/$c"
        done
        chmod +x "$TMPDIR"/bin/*
        export LOG="$TMPDIR/uninstalls" PATH="$TMPDIR/bin:$PATH"
        touch "$LOG"

        bash "$TMPDIR/repo/update.sh" < /dev/null > "$TMPDIR/out" 2>&1 \
          || { echo "update.sh failed without a terminal:" >&2; cat "$TMPDIR/out" >&2; exit 1; }
        if grep -q 'org.example' "$LOG" || ! cmp -s "$TMPDIR/before" "$TMPDIR/repo/flatpak-packages.txt"; then
          echo "update.sh changed apps without a terminal:" >&2; cat "$LOG" "$TMPDIR/out" >&2; exit 1
        fi

        # Apps are asked in sorted order: n for Drop, Enter for Keep.
        printf 'n\n\n' | script -qec "bash $TMPDIR/repo/update.sh" /dev/null > "$TMPDIR/out" 2>&1 \
          || { echo "update.sh failed on a terminal:" >&2; cat "$TMPDIR/out" >&2; exit 1; }
        grep -qx 'uninstall -y --system org.example.Drop' "$LOG" \
          && grep -qx 'uninstall -y --user org.example.Drop' "$LOG" \
          || { echo "Drop was not uninstalled from both installations:" >&2; cat "$LOG" "$TMPDIR/out" >&2; exit 1; }
        grep -qx 'org.example.Keep' "$TMPDIR/repo/flatpak-packages.txt" \
          || { echo "Keep was not added to the manifest:" >&2; cat "$TMPDIR/repo/flatpak-packages.txt" "$TMPDIR/out" >&2; exit 1; }
        if grep -q 'Wanted\|Keep' "$LOG"; then
          echo "a listed or kept app was uninstalled:" >&2; cat "$LOG" >&2; exit 1
        fi
        touch $out
      '';

  format = pkgs.runCommand "check-format" { nativeBuildInputs = [ self.formatter.x86_64-linux ]; } ''
    cd ${self}
    nixfmt --check $(find . -name '*.nix')
    touch $out
  '';

  # repo-manifest.nix fills the field defaults, filters by role and lays out
  # checkout paths; every manifest consumer relies on these three rules.
  repo-manifest-rules =
    let
      manifest = import ../repo-manifest.nix {
        inherit lib;
        file = builtins.toFile "repos.toml" ''
          [[repos]]
          remote = "https://example.com/a.git"
          path = "code/team/a"

          [[repos]]
          remote = "https://example.com/b.git"
          path = "code/b"
          targets = ["headless"]
          shallow = false
          graph = false
        '';
      };
      a = builtins.elemAt manifest.repos 0;
      b = builtins.elemAt manifest.repos 1;
      expect =
        name: got: want:
        lib.assertMsg (got == want) "${name}: got ${builtins.toJSON got}, want ${builtins.toJSON want}";
    in
    assert expect "defaults" { inherit (a) targets shallow graph; } {
      targets = [
        "workstation"
        "headless"
      ];
      shallow = true;
      graph = true;
    };
    assert expect "explicit values win" { inherit (b) targets shallow graph; } {
      targets = [ "headless" ];
      shallow = false;
      graph = false;
    };
    assert expect "workstation filter" (map (r: r.path) (manifest.reposFor "workstation")) [
      "code/team/a"
    ];
    assert expect "headless filter" (map (r: r.path) (manifest.reposFor "headless")) [
      "code/team/a"
      "code/b"
    ];
    assert expect "destinationFor" (manifest.destinationFor "/var/lib/code" a) "/var/lib/code/team/a";
    pkgs.writeText "check-repo-manifest-rules" "ok";
}
