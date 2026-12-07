{
  pkgs,
  lib,
  self,
  ...
}:
{
  # C10: one neovim module. No second config file, no plugin declared
  # twice, which-key set up once.
  nvim-single-module =
    let
      nv = self.homeConfigurations.orre.config.programs.neovim;
    in
    pkgs.runCommand "check-nvim-single-module"
      {
        plugins = lib.concatMapStringsSep "\n" (p: (p.plugin or p).name) nv.plugins;
        inherit (nv) initLua;
        passAsFile = [
          "plugins"
          "initLua"
        ];
      }
      ''
        [ ! -e ${self}/neovim-config.nix ] \
          || { echo "neovim-config.nix still exists next to neovim.nix" >&2; exit 1; }
        dups=$(sort "$pluginsPath" | uniq -d)
        [ -z "$dups" ] || { echo "plugins declared twice: $dups" >&2; exit 1; }
        n=$(grep -c 'which-key").setup\|wk.setup' "$initLuaPath" || true)
        [ "$n" -le 1 ] || { echo "which-key set up $n times" >&2; exit 1; }
        touch $out
      '';

  # C10: g:clipboard is forced to wl-copy only under Wayland; darwin, X11
  # and ssh sessions keep neovim's own provider detection.
  nvim-clipboard-wayland-only =
    let
      gen = self.homeConfigurations.orre.activationPackage;
      nvim = self.homeConfigurations.orre.config.programs.neovim.finalPackage;
    in
    pkgs.runCommand "check-nvim-clipboard-wayland-only" { } ''
      export HOME=$TMPDIR
      export XDG_CONFIG_HOME=${gen}/home-files/.config
      export XDG_DATA_HOME=${gen}/home-files/.local/share
      probe() {
        ${nvim}/bin/nvim --headless \
          +'lua io.stdout:write(vim.g.clipboard and "set" or "unset", "\n")' +q 2> /dev/null
      }
      unset WAYLAND_DISPLAY
      [ "$(probe)" = unset ] \
        || { echo "g:clipboard is forced without WAYLAND_DISPLAY" >&2; exit 1; }
      [ "$(WAYLAND_DISPLAY=wayland-0 probe)" = set ] \
        || { echo "g:clipboard is not set under WAYLAND_DISPLAY" >&2; exit 1; }
      touch $out
    '';

  # D10: the diagnostic maps call nothing neovim 0.12 deprecates.
  nvim-no-deprecated-diagnostic-maps =
    let
      gen = self.homeConfigurations.orre.activationPackage;
      nvim = self.homeConfigurations.orre.config.programs.neovim.finalPackage;
    in
    pkgs.runCommand "check-nvim-no-deprecated-diagnostic-maps" { } ''
      export HOME=$TMPDIR
      export XDG_CONFIG_HOME=${gen}/home-files/.config
      export XDG_DATA_HOME=${gen}/home-files/.local/share
      got=$(${nvim}/bin/nvim --headless \
        +'lua for _, lhs in ipairs({ "[d", "]d" }) do vim.fn.maparg(lhs, "n", false, true).callback() end' \
        +'lua io.stdout:write(vim.fn.execute("messages"), "\n")' +q 2> /dev/null)
      case "$got" in
        *deprecated*) echo "diagnostic map calls a deprecated function: $got" >&2; exit 1 ;;
      esac
      touch $out
    '';

  # C33: which-key add() entries with a rhs are descriptions only; the
  # fugitive leader maps must be real keymaps.
  nvim-fugitive-maps-bound =
    let
      gen = self.homeConfigurations.orre.activationPackage;
      nvim = self.homeConfigurations.orre.config.programs.neovim.finalPackage;
    in
    pkgs.runCommand "check-nvim-fugitive-maps-bound" { } ''
      export HOME=$TMPDIR
      export XDG_CONFIG_HOME=${gen}/home-files/.config
      export XDG_DATA_HOME=${gen}/home-files/.local/share
      ${nvim}/bin/nvim --headless \
        +'lua for _, lhs in ipairs({ " gs", " gc", " gl", " gd" }) do if vim.fn.maparg(lhs, "n") == "" then io.stderr:write("unbound leader map: ", lhs, "\n") vim.cmd("cquit 1") end end' \
        +q
      touch $out
    '';

  # C32: init.vim (extraConfig) is sourced before initLua sets mapleader,
  # so <leader> maps written there bind to backslash.
  nvim-grep-maps-on-leader =
    let
      gen = self.homeConfigurations.orre.activationPackage;
      nvim = self.homeConfigurations.orre.config.programs.neovim.finalPackage;
    in
    pkgs.runCommand "check-nvim-grep-maps-on-leader" { } ''
      export HOME=$TMPDIR
      export XDG_CONFIG_HOME=${gen}/home-files/.config
      export XDG_DATA_HOME=${gen}/home-files/.local/share
      ${nvim}/bin/nvim --headless \
        +'lua for _, lhs in ipairs({ " gg", " gw" }) do if vim.fn.maparg(lhs, "n") == "" then io.stderr:write("unbound leader map: ", lhs, "\n") vim.cmd("cquit 1") end end' \
        +'lua for _, lhs in ipairs({ "\\gg", "\\gw" }) do if vim.fn.maparg(lhs, "n") ~= "" then io.stderr:write("map bound to backslash: ", lhs, "\n") vim.cmd("cquit 1") end end' \
        +q
      touch $out
    '';

  # O12: the Nix-provided language servers must win over copies in user
  # bin dirs (~/.npm-packages/bin), so the wrapper prefixes PATH.
  nvim-servers-win-on-path =
    let
      gen = self.homeConfigurations.orre.activationPackage;
      nvim = self.homeConfigurations.orre.config.programs.neovim.finalPackage;
    in
    pkgs.runCommand "check-nvim-servers-win-on-path" { } ''
      export HOME=$TMPDIR
      export XDG_CONFIG_HOME=${gen}/home-files/.config
      export XDG_DATA_HOME=${gen}/home-files/.local/share
      mkdir -p $TMPDIR/shadow
      printf '#!/bin/sh\nexit 1\n' > $TMPDIR/shadow/typescript-language-server
      chmod +x $TMPDIR/shadow/typescript-language-server
      PATH=$TMPDIR/shadow:$PATH ${nvim}/bin/nvim --headless \
        +'lua local p = vim.fn.exepath("typescript-language-server") if not p:match("^/nix/store") then io.stderr:write("language server shadowed: ", p, "\n") vim.cmd("cquit 1") end' \
        +q
      touch $out
    '';

  # T16: every formatter in extraPackages is wired into conform; the repo
  # formats nix with nixfmt, not nixpkgs-fmt.
  nvim-no-unwired-formatters =
    pkgs.runCommand "check-nvim-no-unwired-formatters"
      {
        extraPackages =
          lib.concatMapStringsSep "\n" lib.getName
            self.homeConfigurations.orre.config.programs.neovim.extraPackages;
        passAsFile = [ "extraPackages" ];
      }
      ''
        if grep -nx 'prettier\|stylua\|nixpkgs-fmt' "$extraPackagesPath" >&2; then
          echo "formatter installed but not wired into conform" >&2
          exit 1
        fi
        touch $out
      '';

  # O7: language servers come from extraPackages; mason would download
  # dynamically linked copies that shadow them and fail on NixOS.
  nvim-no-mason =
    let
      nv = self.homeConfigurations.orre.config.programs.neovim;
    in
    pkgs.runCommand "check-nvim-no-mason"
      {
        plugins = lib.concatMapStringsSep "\n" (p: (p.plugin or p).name) nv.plugins;
        inherit (nv) initLua;
        passAsFile = [
          "plugins"
          "initLua"
        ];
      }
      ''
        if grep -n mason "$pluginsPath" "$initLuaPath" >&2; then
          echo "mason is still installed or set up" >&2
          exit 1
        fi
        touch $out
      '';

  # C25: the packaged nvim-treesitter is the main branch, whose setup()
  # ignores highlight/indent; highlighting must be started per buffer.
  nvim-treesitter-active =
    let
      gen = self.homeConfigurations.orre.activationPackage;
      nvim = self.homeConfigurations.orre.config.programs.neovim.finalPackage;
    in
    pkgs.runCommand "check-nvim-treesitter-active" { } ''
      export HOME=$TMPDIR
      export XDG_CONFIG_HOME=${gen}/home-files/.config
      export XDG_DATA_HOME=${gen}/home-files/.local/share
      printf 'def f():\n    return 1\n' > "$TMPDIR/x.py"
      got=$(${nvim}/bin/nvim --headless "$TMPDIR/x.py" \
        +'lua io.stdout:write(tostring(vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()] ~= nil), " ", vim.bo.indentexpr, "\n")' \
        +q 2> /dev/null)
      case "$got" in
        "true v:lua.require'nvim-treesitter'.indentexpr()") ;;
        *) echo "treesitter not active on a python buffer: got '$got'" >&2; exit 1 ;;
      esac
      touch $out
    '';

  # C29: python buffers get no 2-space setlocal or retab-on-save; conform's
  # ruff_format owns python indentation and the two fought on every save.
  nvim-no-python-retab =
    pkgs.runCommand "check-nvim-no-python-retab"
      {
        cfg = self.homeConfigurations.orre.config.programs.neovim.extraConfig;
        passAsFile = [ "cfg" ];
      }
      ''
        if grep -n 'retab\|FileType python setlocal' "$cfgPath" >&2; then
          echo "python retab autocmd still in the rendered neovim config" >&2
          exit 1
        fi
        touch $out
      '';
}
