{ pkgs, modulesPath, ... }:

# NixOS host for the KiroCrew EC2 instance. Works two ways:
#   1. Baked AMI  — via the `amazon` nixos-generators format
#      (flake.nix packages.<system>.kirocrew-ami).
#   2. Live box   — `nixos-rebuild --flake .#kirocrew-ec2 --target-host` onto a
#      running official NixOS AMI.
# For (2) the config must itself supply the EC2 boot/rootfs/amazon-init, so we
# import the canonical amazon-image profile below. That import is idempotent:
# nixos-generators' `amazon` format pulls in the SAME module, and NixOS dedupes
# imports by path, so this is safe for the baked-AMI path too.
{
  imports = [
    "${modulesPath}/virtualisation/amazon-image.nix"
    ./kirocrew-security.nix
    ./kirocrew-disk-check.nix
    ./pasta.nix
    ./kirocrew-vault-git.nix
    ./kirocrew-sops.nix
    ./kirocrew-code.nix
    ./kirocrew-obsidian-xpra.nix
    ./kirocrew-ollama.nix
    ./kirocrew-claude-egress.nix
    ./kirocrew-claude-remote.nix
  ];

  # The stock AMI has a 249 MiB /boot partition, which fits two kernel/initrd
  # pairs but fills up if GRUB retains additional generations.
  boot.loader.grub.configurationLimit = 2;

  networking.hostName = "kirocrew";
  nix = {
    settings = {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      auto-optimise-store = true;
    };
    # ── Automatic store cleanup ────────────────────────────────────────────────
    # This box is a long-lived agent workspace on a fixed 79G root and had filled
    # to 100% because every `nixos-rebuild switch` pins another system generation
    # as a live GC root, so a plain `nix-collect-garbage` reclaims nothing until
    # old generations are deleted. Delete generations older than 14 days weekly
    # (keeps recent rollback points) and hard-link identical store paths to shrink
    # the store further. Manual `nixos-rebuild switch` still works unchanged.
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 14d";
    };
  };

  services = {
    # Journald would otherwise grow to 10% of the 79G root (default SystemMaxUse).
    journald.settings.Journal.SystemMaxUse = "1G";

    # ── SSH: key-only, reachable over SSM (no public port) ─────────────────────
    # sshd still runs, but you reach it THROUGH the SSM tunnel (AWS-StartSSHSession),
    # so the security group needs no inbound rule. root stays key-only via the
    # launch key amazon-init injects.
    openssh = {
      enable = true;
      # SSM reaches sshd over loopback, which the firewall always accepts.
      openFirewall = false;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "prohibit-password";
        X11Forwarding = true;
      };
      extraConfig = ''
        XAuthLocation ${pkgs.xauth}/bin/xauth
      '';
    };

    # ── SSM agent: the box's outbound control channel ──────────────────────────
    # Enables Session Manager (shell), SSH-over-SSM (nixos-rebuild --target-host
    # via a ProxyCommand), and port-forwarding (Obsidian web) with ZERO inbound
    # ports. Requires an instance profile carrying AmazonSSMManagedInstanceCore
    # (attach at launch with --iam-instance-profile). The stock NixOS AMI does not
    # run this agent, so the FIRST rebuild bootstraps it (see nixos/kirocrew.md).
    amazon-ssm-agent.enable = true;
  };

  # ── Memory: compressed RAM swap ────────────────────────────────────────────
  # A safety net against transient memory spikes (cargo builds, agent
  # sessions). zram is compressed, RAM-backed swap that needs no disk. Sized to
  # 50% of RAM so a burst pages into compressed RAM instead of OOM-killing.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50;
  };

  # ── User settings ──────────────────────────────────────────────────────────
  # apply-ec2-data installs the EC2 launch key for root at boot; the static
  # immutable-user lockout check cannot observe that runtime credential.
  users.allowNoPasswordLogin = true;
  users.mutableUsers = false;

  # ── Packages ───────────────────────────────────────────────────────────────
  environment.systemPackages = with pkgs; [
    # ── X11-forwarded browsers ───────────────────────────────────────────────
    # Connect with: ssh -XC via the SSM ProxyCommand, then run chromium/firefox.
    chromium
    firefox
    xauth
    dejavu_fonts
    liberation_ttf
    # ── Terminal multiplexer ─────────────────────────────────────────────────
    # Zellij stays available for the SSH-over-SSM connection and the
    # `kirocrew-zellij` launcher. There is no browser terminal: administrator
    # shell access is SSM-only (no writable web terminal on any port).
    zellij
    # ── Vault git management ──────────────────────────────────────────────────
    git
    git-crypt
  ];

  # Vault storage is a git-crypt-encrypted git checkout managed by
  # kirocrew-vault-git.nix (the kirocrew user owns the repo). The former read-only S3
  # mount module was removed; see docs/adr/002 for the history.

  # zsh as a valid login shell; home-manager (./home.nix) manages its config.
  programs.zsh.enable = true;

  system.stateVersion = "25.05";
}
