{
  config,
  lib,
  pkgs,
  ...
}:

# Reusable NixOS module: system packages for the KiroCrew EC2 host (the
# claude-remote ticket pipeline, code-review-graph and the vault).
{
  # "obsidian" is permitted for the browser-Obsidian service
  # (kirocrew-obsidian-xpra.nix); "claude-code" for claude-remote.
  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "obsidian"
      "claude-code"
    ];

  # ── Dependencies ───────────────────────────────────────────────────────────
  environment.systemPackages = with pkgs; [
    python313
    nodejs_22
    git
    glab
    curl
    claude-code
    stdenv.cc.cc.lib # libstdc++.so.6 for prebuilt Python wheels
    uv # installs code-review-graph for the kirocrew user (see launcher.py)
  ];

  # ── Enable lingering for operator user service (workstation profiles) ──────
  users.users.orre.linger = true;

  # ── LD_LIBRARY_PATH for libstdc++ (system-wide shellInit) ──────────────────
  # orre's ~/.local/bin is on orre's PATH via home.sessionPath (home.nix). It
  # must not be added here: shellInit runs for every user, root included, and
  # would put an orre-writable directory ahead of system binaries.
  environment.shellInit = ''
    export LD_LIBRARY_PATH="${pkgs.stdenv.cc.cc.lib}/lib:''${LD_LIBRARY_PATH:-}"
  '';
}
