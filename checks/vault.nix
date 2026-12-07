{
  pkgs,
  lib,
  self,
  ...
}:
{
  # Vault → Drive export: only the work profile gets the unit and timer,
  # and the sync keeps its safety flags.
  vault-drive-export-gated =
    let
      work = self.homeConfigurations.orre.config.systemd.user;
      personal = self.homeConfigurations.orre-personal.config.systemd.user;
    in
    pkgs.runCommand "check-vault-drive-export-gated"
      {
        workService = lib.boolToString (work.services ? vault-drive-export);
        workTimer = lib.boolToString (work.timers ? vault-drive-export);
        personalService = lib.boolToString (personal.services ? vault-drive-export);
        personalTimer = lib.boolToString (personal.timers ? vault-drive-export);
        execStart = work.services.vault-drive-export.Service.ExecStart or "";
        restart = work.services.vault-drive-export.Service.Restart or "";
        noRestart = toString (work.services.vault-drive-export.Service.RestartPreventExitStatus or "");
      }
      ''
        [ "$restart" = on-failure ] || {
          echo "vault-drive-export.service lacks Restart=on-failure (got '$restart')" >&2
          exit 1
        }
        # Exit 3 is a refusal (sharing, cap, ciphertext, duplicates): retrying cannot help.
        [ "$noRestart" = 3 ] || {
          echo "vault-drive-export.service lacks RestartPreventExitStatus=3 (got '$noRestart')" >&2
          exit 1
        }
        [ "$workService/$workTimer" = true/true ] || {
          echo "orre lacks the vault-drive-export service or timer" >&2
          exit 1
        }
        [ "$personalService/$personalTimer" = false/false ] || {
          echo "orre-personal installs vault-drive-export" >&2
          exit 1
        }
        for flag in 'gdrive:readpeakVault' '--drive-metadata-permissions read' \
          --delete-excluded --checksum '--max-delete "$cap"' '--files-from-raw' \
          'ls-files -z --cached --others --exclude-standard'; do
          grep -q -- "$flag" "$execStart" || {
            echo "the export script lacks $flag" >&2
            exit 1
          }
        done
        # git's --exclude-standard picks the list; no rclone --exclude* flag.
        if grep -oE -- '--exclude[-a-z]*' "$execStart" | grep -qvx -- '--exclude-standard'; then
          echo "the export script passes --exclude; the upload list is the only filter" >&2
          exit 1
        fi
        for dep in git gnugrep jq; do
          grep -q -- "-$dep-" "$execStart" || {
            echo "the export script does not put $dep on its PATH" >&2
            exit 1
          }
        done
        touch $out
      '';

  # Vault → Drive export behaviour: runs the built script in scratch
  # vaults against a stub rclone that answers lsjson with canned Drive
  # permission listings and records every call. The vault's files that
  # git does not ignore, minus .claude/, are mirrored to "readpeakVault"
  # only while nothing there is shared; a
  # locked vault or a git operation in progress never reaches rclone.
  vault-drive-export-behaviour =
    let
      # writeShellApplication puts its runtimeInputs ahead of PATH, so
      # the stub goes in as the script's rclone. Each call is one line
      # in calls, its arguments joined by |, so a remote name split at
      # its space shows up.
      rclone = pkgs.writeShellScriptBin "rclone" ''
        printf '%s|' "$@" >> "$RCLONE_LOG/calls"
        echo >> "$RCLONE_LOG/calls"
        case "$1" in
          lsjson)
            case "''${!#}" in
              gdrive:)
                if [ -e "$RCLONE_LOG/root.json" ]; then cat "$RCLONE_LOG/root.json"; else echo '[]'; fi ;;
              "gdrive:readpeakVault")
                [ -e "$RCLONE_LOG/tree.json" ] || { echo "directory not found" >&2; exit 3; }
                cat "$RCLONE_LOG/tree.json" ;;
              *) echo "stub rclone: unexpected lsjson of ''${!#}" >&2; exit 2 ;;
            esac ;;
          # The upload list is a temp file the export removes; keep a copy.
          # RCLONE_FAIL=1: record the call, then fail like a Drive error.
          sync)
            prev=
            for a in "$@"; do
              [ "$prev" = --files-from-raw ] && cp "$a" "$RCLONE_LOG/files"
              prev=$a
            done
            [ -z "''${RCLONE_FAIL:-}" ] ;;
          # A purge-fails file in the log dir fails only the purge.
          purge) [ -z "''${RCLONE_FAIL:-}" ] && [ ! -e "$RCLONE_LOG/purge-fails" ] ;;
          *) echo "stub rclone: unexpected command $1" >&2; exit 2 ;;
        esac
      '';
      script = import ../vault-drive-export-script.nix {
        inherit pkgs lib rclone;
        vault = ".";
      };
    in
    pkgs.runCommand "check-vault-drive-export-behaviour"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.findutils
          pkgs.git
          pkgs.gnugrep
          pkgs.jq
        ];
      }
      ''
        export HOME="$TMPDIR"
        note() { mkdir -p "$(dirname "$1")"; printf -- "$2" > "$1"; }
        # track <case>: put every file in the scratch vault <case> in
        # its git index (git init on first use).
        track() {
          [ -e "$TMPDIR/$1/.git" ] || git init -q "$TMPDIR/$1"
          git -C "$TMPDIR/$1" add -A
        }
        # vault <case>: a scratch unlocked vault with a few tracked notes.
        vault() {
          note "$TMPDIR/$1/Home.md" '# Home\n'
          note "$TMPDIR/$1/1. Projects/Plan.md" 'plan\n'
          note "$TMPDIR/$1/#ideas.md" 'ideas\n'
          track "$1"
        }
        owner='{"emailAddress":"oscar.henriksson@readpeak.com","id":"o","role":"owner","type":"user"}'
        own="[$owner]"
        user="[$owner,{\"emailAddress\":\"someone@readpeak.com\",\"id\":\"u\",\"role\":\"reader\",\"type\":\"user\"}]"
        link="[$owner,{\"id\":\"anyoneWithLink\",\"role\":\"reader\",\"type\":\"anyone\"}]"
        group="[$owner,{\"emailAddress\":\"team@readpeak.com\",\"id\":\"g\",\"role\":\"writer\",\"type\":\"group\"}]"
        domain="[$owner,{\"domain\":\"readpeak.com\",\"id\":\"d\",\"role\":\"reader\",\"type\":\"domain\"}]"
        # e <path> dir|file [permissions]: one lsjson entry, with the
        # permissions as a JSON string the way rclone reports them;
        # without permissions, no Metadata.
        e() {
          if [ $# -ge 3 ]; then
            jq -nc --arg p "$1" --arg d "$2" --arg m "$3" \
              '{Path: $p, Name: ($p | split("/") | last), IsDir: ($d == "dir"), Metadata: {permissions: $m}}'
          else
            jq -nc --arg p "$1" --arg d "$2" \
              '{Path: $p, Name: ($p | split("/") | last), IsDir: ($d == "dir")}'
          fi
        }
        # listing <case> root|tree: the entries on stdin become what
        # lsjson returns for gdrive: (root) or the folder (tree).
        listing() { mkdir -p "$TMPDIR/log-$1"; jq -s . > "$TMPDIR/log-$1/$2.json"; }
        calls() { cat "$TMPDIR/log-$1/calls" >&2; }
        called() {
          grep -qE -- "$2" "$TMPDIR/log-$1/calls" \
            || { echo "$1: no rclone call matches $2; calls:" >&2; calls "$1"; exit 1; }
        }
        not_called() {
          ! grep -qE -- "$2" "$TMPDIR/log-$1/calls" \
            || { echo "$1: unexpected rclone call matching $2 $3; calls:" >&2; calls "$1"; exit 1; }
        }
        says() {
          grep -qiE -- "$2" "$TMPDIR/log-$1/stderr" \
            || { echo "$1: stderr lacks $2: $(cat "$TMPDIR/log-$1/stderr")" >&2; exit 1; }
        }
        # run <expect> <case>: run the export in the scratch vault <case>.
        #   ok           exit 0
        #   refuse       exit 3 (systemd does not retry), no sync, purge or delete
        #   fail         non-zero exit other than 3, no sync, purge or delete
        #   rclone-fail  sync failing (RCLONE_FAIL=1), non-zero exit other than 3
        run() {
          expect=$1 c=$2
          export RCLONE_LOG="$TMPDIR/log-$c"
          mkdir -p "$RCLONE_LOG"
          rc=0
          (cd "$TMPDIR/$c" && if [ "$expect" = rclone-fail ]; then export RCLONE_FAIL=1; fi \
            && "${script}/bin/vault-drive-export") \
            2> "$RCLONE_LOG/stderr" || rc=$?
          touch "$RCLONE_LOG/calls"
          case "$expect" in
            ok) [ "$rc" -eq 0 ] \
              || { echo "export failed in $c:" >&2; cat "$RCLONE_LOG/stderr" >&2; exit 1; } ;;
            refuse) [ "$rc" -eq 3 ] \
              || { echo "export in $c exited $rc; expected a refusal (3):" >&2; cat "$RCLONE_LOG/stderr" >&2; exit 1; }
              not_called "$c" '^(sync|purge|delete)\|' "when refusing" ;;
            fail) [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ] \
              || { echo "export in $c exited $rc; expected a failure other than 3" >&2; exit 1; }
              not_called "$c" '^(sync|purge|delete)\|' "when failing" ;;
            rclone-fail) [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ] \
              || { echo "export in $c exited $rc although rclone failed; expected a failure other than 3" >&2; exit 1; } ;;
            *) echo "run: unknown expectation $expect" >&2; exit 1 ;;
          esac
        }
        # uploads <case> <path>...: the sync's upload list is exactly these paths.
        uploads() {
          c=$1
          shift
          [ -e "$TMPDIR/log-$c/files" ] || { echo "$c: sync got no --files-from-raw list" >&2; calls "$c"; exit 1; }
          want=$(printf '%s\n' "$@" | LC_ALL=C sort)
          got=$(LC_ALL=C sort "$TMPDIR/log-$c/files")
          [ "$got" = "$want" ] \
            || { printf '%s: upload list is\n%s\nwant\n%s\n' "$c" "$got" "$want" >&2; exit 1; }
        }
        sync_re='^sync\|\.\|gdrive:readpeakVault\|'

        # Owner only: the folder and everything in it are private, so every
        # file git does not ignore (tracked or untracked, the archive and
        # .llm-wiki included) is mirrored, minus .claude/ at any depth,
        # even where tracked. Gitignored files and tracked files missing
        # from the tree stay off Drive.
        vault private
        note "$TMPDIR/private/.gitignore" '/.lancedb/\n/.obsidian/\n/.trash/\n/.history/\nignored.md\n'
        note "$TMPDIR/private/.obsidian/app.json" '{}\n'
        note "$TMPDIR/private/.trash/Old.md" 'old\n'
        note "$TMPDIR/private/.history/Home.md" 'old home\n'
        note "$TMPDIR/private/4. Archive/Done.md" 'done\n'
        note "$TMPDIR/private/.claude/settings.local.json" '{"token":"secret"}\n'
        note "$TMPDIR/private/1. Projects/.claude/notes.md" 'agent\n'
        note "$TMPDIR/private/Deleted.md" 'deleted\n'
        track private
        rm "$TMPDIR/private/Deleted.md"
        note "$TMPDIR/private/.lancedb/x" 'index\n'
        note "$TMPDIR/private/ignored.md" 'ignored\n'
        note "$TMPDIR/private/0. Inbox/Daily/x.md" 'daily\n'
        note "$TMPDIR/private/.llm-wiki/generated/y.md" 'wiki\n'
        note "$TMPDIR/private/.claude/untracked.md" 'agent\n'
        { e 'readpeakVault' dir "$own"; e 'other' dir "$link"; } | listing private root
        { e 'Home.md' file "$own"; e '1. Projects' dir "$own"; e '1. Projects/Plan.md' file "$own"; } \
          | listing private tree
        run ok private
        called private '^lsjson\|--dirs-only\|--metadata\|--drive-metadata-permissions\|read\|gdrive:\|$'
        called private '^lsjson\|-R\|--metadata\|--drive-metadata-permissions\|read\|gdrive:readpeakVault\|$'
        called private "$sync_re"
        for flag in '--files-from-raw' '--delete-excluded' '--checksum' '--max-delete|50'; do
          grep "^sync|" "$TMPDIR/log-private/calls" | grep -qF -- "|$flag|" \
            || { echo "private: sync lacks $flag; calls:" >&2; calls private; exit 1; }
        done
        not_called private '--exclude\|' "(the upload list is the only filter)"
        not_called private '^purge\|' "without a pasta-export folder"
        uploads private 'Home.md' '1. Projects/Plan.md' '#ideas.md' '.gitignore' \
          '4. Archive/Done.md' '0. Inbox/Daily/x.md' '.llm-wiki/generated/y.md'

        # The vault as a git worktree: .git is a file naming the git dir.
        git init -q --separate-git-dir "$TMPDIR/gitdir-gitfile" "$TMPDIR/gitfile"
        vault gitfile
        e 'readpeakVault' dir "$own" | listing gitfile root
        e 'Home.md' file "$own" | listing gitfile tree
        run ok gitfile
        uploads gitfile 'Home.md' '1. Projects/Plan.md' '#ideas.md'
        git init -q --separate-git-dir "$TMPDIR/gitdir-busy-gitfile" "$TMPDIR/busy-gitfile"
        vault busy-gitfile
        note "$TMPDIR/gitdir-busy-gitfile/MERGE_HEAD" ""
        run ok busy-gitfile
        not_called busy-gitfile . "during a git operation in the gitfile's git dir"

        # A tracked file still in git-crypt ciphertext (smudge filter not
        # run): refuse before any rclone call.
        vault cipher
        note "$TMPDIR/cipher/1. Projects/Secret.md" '\0GITCRYPT\0ciphertext'
        track cipher
        run refuse cipher
        not_called cipher . "with a ciphertext file in the vault"
        says cipher 'GITCRYPT|ciphertext|encrypted'
        says cipher 'Secret\.md'

        # Two readpeakVault folders on Drive: refuse and say which to delete.
        vault twofolders
        { e 'readpeakVault' dir "$own"; e 'readpeakVault' dir "$own"; } | listing twofolders root
        e 'Home.md' file "$own" | listing twofolders tree
        run refuse twofolders
        says twofolders 'delete'

        # Duplicate paths inside the folder: refuse and point at rclone dedupe.
        vault duppaths
        e 'readpeakVault' dir "$own" | listing duppaths root
        { e 'Home.md' file "$own"; e 'Home.md' file "$own"; } | listing duppaths tree
        run refuse duppaths
        says duppaths 'rclone dedupe gdrive:readpeakVault'

        # Shared beyond the owner, on the folder or anything in it: refuse.
        for kind in user link group domain; do
          for where in folder file subdir; do
            c="shared-$kind-$where"
            perms=''${!kind}
            vault "$c"
            f=$own d=$own s=$own
            case "$where" in folder) f=$perms ;; file) d=$perms ;; subdir) s=$perms ;; esac
            { e 'readpeakVault' dir "$f"; e 'pasta-export' dir "$own"; } | listing "$c" root
            { e 'Home.md' file "$d"; e '1. Projects' dir "$s"; e '1. Projects/Plan.md' file "$own"; } \
              | listing "$c" tree
            run refuse "$c"
            says "$c" 'shared'
          done
        done

        # Permissions missing from the listing: unknown, so refuse.
        vault noperms
        e 'readpeakVault' dir "$own" | listing noperms root
        { e 'Home.md' file "$own"; e '1. Projects/Plan.md' file; } | listing noperms tree
        run refuse noperms
        vault nofolderperms
        e 'readpeakVault' dir | listing nofolderperms root
        e 'Home.md' file "$own" | listing nofolderperms tree
        run refuse nofolderperms

        # First run: no folder yet, so the guard passes and the sync creates it.
        vault first
        e 'other' dir "$link" | listing first root
        run ok first
        called first "$sync_re"
        not_called first '^lsjson\|-R\|' "of a folder that does not exist"

        # Migration: an old pasta-export folder is purged after a
        # successful sync, never after a failed one.
        vault migrate
        { e 'readpeakVault' dir "$own"; e 'pasta-export' dir "$own"; } | listing migrate root
        e 'Home.md' file "$own" | listing migrate tree
        run ok migrate
        [ "$(grep -oE '^(sync|purge)' "$TMPDIR/log-migrate/calls" | tr '\n' ' ')" = 'sync purge ' ] \
          || { echo "migrate: expected a sync, then a purge; calls:" >&2; calls migrate; exit 1; }
        called migrate '^purge\|gdrive:pasta-export\|$'
        vault migratefail
        e 'pasta-export' dir "$own" | listing migratefail root
        run rclone-fail migratefail
        called migratefail "$sync_re"
        not_called migratefail '^purge\|' "after a failed sync"
        # A failed purge only warns; the sync succeeded, so the run does too.
        vault purgefail
        e 'pasta-export' dir "$own" | listing purgefail root
        touch "$TMPDIR/log-purgefail/purge-fails"
        run ok purgefail
        called purgefail '^purge\|gdrive:pasta-export\|$'
        says purgefail 'pasta-export'

        # Deletion cap: 10% of the mirrored files (minimum 50). 600 files
        # in the upload list (.gitignore, Home.md, 299 tracked and 299
        # untracked notes) give a cap of 60; 60 files on Drive missing
        # from the upload list sync, 61 fail without any deletion. Files
        # under .claude/ or gitignored paths that are already on Drive
        # count as deletions too (--delete-excluded removes them).
        for c in cap-60 cap-61 cap-excluded; do
          note "$TMPDIR/$c/.gitignore" '/.lancedb/\n'
          note "$TMPDIR/$c/Home.md" '# Home\n'
          for i in $(seq 1 299); do note "$TMPDIR/$c/Notes/N$i.md" 'n\n'; done
          for i in $(seq 1 100); do note "$TMPDIR/$c/.claude/C$i.md" 'c\n'; done
          for i in $(seq 1 100); do note "$TMPDIR/$c/.lancedb/L$i" 'l\n'; done
          track "$c"
          for i in $(seq 1 299); do note "$TMPDIR/$c/Untracked/U$i.md" 'u\n'; done
          e 'readpeakVault' dir "$own" | listing "$c" root
        done
        for gone in 60 61; do
          { e 'Home.md' file "$own"; for i in $(seq 1 "$gone"); do e "Old/G$i.md" file "$own"; done; } \
            | listing "cap-$gone" tree
        done
        { e 'Home.md' file "$own"; for i in $(seq 1 31); do e ".claude/C$i.md" file "$own"; done
          for i in $(seq 1 30); do e ".lancedb/L$i" file "$own"; done; } | listing cap-excluded tree
        run ok cap-60
        called cap-60 "$sync_re"
        grep '^sync|' "$TMPDIR/log-cap-60/calls" | grep -qF -- '|--max-delete|60|' \
          || { echo "cap-60: sync lacks --max-delete 60; calls:" >&2; calls cap-60; exit 1; }
        for c in cap-61 cap-excluded; do
          run refuse "$c"
          grep -qE '(^|[^0-9])61([^0-9].*[^0-9]|[^0-9])60([^0-9]|$)' "$TMPDIR/log-$c/stderr" \
            || { echo "$c: stderr does not name 61 and the cap 60: $(cat "$TMPDIR/log-$c/stderr")" >&2; exit 1; }
        done

        # Locked vault: git-crypt header in Home.md, no rclone call at all.
        note "$TMPDIR/locked/Home.md" '\0GITCRYPT\0ciphertext'
        run ok locked
        not_called locked . "on a locked vault"

        # No Home.md: the lock state is unknown, so fail closed.
        note "$TMPDIR/nohome/Plan.md" 'plan\n'
        run fail nohome
        not_called nohome . "without Home.md"

        # A git operation in progress (rebase, merge, cherry-pick, a held
        # index lock) can leave the tree half-written: skip, no rclone call.
        for op in index.lock rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD; do
          c="busy-$op"
          vault "$c"
          case "$op" in
            rebase-*) mkdir -p "$TMPDIR/$c/.git/$op" ;;
            *) note "$TMPDIR/$c/.git/$op" "" ;;
          esac
          run ok "$c"
          not_called "$c" . "during a git operation ($op)"
        done
        touch $out
      '';
}
