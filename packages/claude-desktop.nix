{ pkgs, llm-agents, ... }:
let
  # The app runs xdg-open with a fixed PATH (/usr/bin:/bin:...), not the
  # wrapper's, and the sandbox's /usr/bin has neither xdg-open nor a browser.
  # Hand links to the host through the desktop portal instead.
  # shortcut: OpenURI takes URLs only; local files need OpenFile with an fd.
  xdgOpenPortal = pkgs.writeShellScriptBin "xdg-open" ''
    exec ${pkgs.systemdMinimal}/bin/busctl --user call org.freedesktop.portal.Desktop \
      /org/freedesktop/portal/desktop org.freedesktop.portal.OpenURI \
      OpenURI 'ssa{sv}' "" "$1" 0
  '';
  claude-desktop =
    llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-desktop.override
      (prev: {
        buildFHSEnv =
          args:
          prev.buildFHSEnv (
            args
            // {
              targetPkgs = p: args.targetPkgs p ++ [ xdgOpenPortal ];
            }
          );
      });
  # The bwrap sandbox replaces /usr, so the host's /etc/fonts/conf.d (symlinks
  # into /usr/share/fontconfig) loads nothing: no family aliases, no
  # ~/.config/fontconfig. Point fontconfig at nixpkgs' own conf.d instead; its
  # 50-user.conf loads the home-manager font dirs and defaultFonts.
  fontsConf = pkgs.writeText "claude-desktop-fonts.conf" ''
    <?xml version="1.0"?>
    <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
    <fontconfig>
      <include ignore_missing="yes">${pkgs.fontconfig.out}/etc/fonts/conf.d</include>
      <cachedir prefix="xdg">fontconfig</cachedir>
    </fontconfig>
  '';
in
{
  home.packages = [
    (pkgs.symlinkJoin {
      name = "claude-desktop-fonts-${claude-desktop.version or "wrapped"}";
      paths = [ claude-desktop ];
      nativeBuildInputs = [ pkgs.makeWrapper ];
      postBuild = ''
        wrapProgram $out/bin/claude-desktop --set FONTCONFIG_FILE ${fontsConf}
      '';
    })
    # The sandbox hides the host's /usr/share/fonts; it only sees fonts in the
    # Nix profile.
    pkgs.noto-fonts
    pkgs.noto-fonts-color-emoji
    pkgs.noto-fonts-cjk-sans
  ];

  # Generic-family aliases, which the sandbox also hides from the host.
  fonts.fontconfig.defaultFonts = {
    sansSerif = [
      "Noto Sans"
      "Noto Sans CJK JP"
    ];
    serif = [
      "Noto Serif"
      "Noto Sans CJK JP"
    ];
    monospace = [
      "Noto Sans Mono"
      "Noto Sans CJK JP"
    ];
    emoji = [ "Noto Color Emoji" ];
  };
}
