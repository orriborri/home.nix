{
  config,
  lib,
  pkgs,
  ...
}:

# KiroCrew declarative configuration module.
# Places static, non-secret configuration files via Home Manager so they
# flow through Nix evaluation onto any target host — no repo checkout needed.
let
  cfg = config.kirocrew;
in
{
  options.readpeak.enable = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Enable ReadPeak repository management and work integrations.";
  };

  options.kirocrew = {
    enable = lib.mkEnableOption "KiroCrew declarative configuration";
    role = lib.mkOption {
      type = lib.types.enum [
        "workstation"
        "headless"
      ];
      default = "workstation";
      description = ''
        Target host role. Controls which repos are cloned and whether
        desktop-specific configuration is applied.
        - "workstation": local desktop machine (full repo set, GUI tools)
        - "headless": EC2/VM agent host (agent-relevant repos only)
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # This role's repos from the manifest, defaults applied, for the clone and
    # crg-register activation scripts (development.nix).
    xdg.configFile."kirocrew/repos.json".text = builtins.toJSON (
      (import ./repo-manifest.nix { inherit lib; }).reposFor cfg.role
    );

    # Declarative SSH known_hosts for Git forges.
    # Replaces the launcher's imperative known_hosts injection.
    # Placed as a separate file; SSH config references it via UserKnownHostsFile.
    home.file.".ssh/known_hosts_kirocrew".text = ''
      gitlab.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAfuCHKVTjquxvt6CM6tdG4SLp1Btn/nOeHHE5UOzRdf
      github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
    '';

    # Ensure SSH reads both the standard and our declarative known_hosts files.
    programs.ssh.extraConfig = ''
      UserKnownHostsFile ~/.ssh/known_hosts ~/.ssh/known_hosts_kirocrew
    '';
  };
}
