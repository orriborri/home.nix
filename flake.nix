{
  description = "Home Manager and NixOS configurations";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixpkgs-stable.url = "github:NixOS/nixpkgs/nixos-26.05";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Official Claude Desktop Linux .deb, repackaged daily. No nixpkgs follows:
    # upstream only tests its own pin.
    llm-agents.url = "github:numtide/llm-agents.nix";
    # Image builders (EC2 AMI etc.) for the KiroCrew NixOS system.
    nixos-generators = {
      url = "github:nix-community/nixos-generators";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.nixlib.follows = "nixpkgs";
    };

    # Secrets management (age-encrypted, decrypted at activation)
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-stable,
      home-manager,
      llm-agents,
      nixos-generators,
      sops-nix,
      ...
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      # Single builder for every Home Manager profile. All profiles share the
      # one CLI-only ./home.nix and differ only by system, username, home dir,
      # and any extra modules (e.g. the COSMIC overlay).
      mkHome =
        {
          system,
          username ? "orre",
          homeDirectory ? null,
          extraModules ? [ ],
        }:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          extraSpecialArgs = {
            pkgs-stable = nixpkgs-stable.legacyPackages.${system};
            inherit llm-agents;
          };
          modules = [
            ./home.nix
            ./codex-policy.nix
            {
              home.username = username;
              home.homeDirectory =
                if homeDirectory != null then
                  homeDirectory
                else if pkgs.stdenv.hostPlatform.isDarwin then
                  "/Users/${username}"
                else
                  "/home/${username}";
            }
          ]
          ++ extraModules;
        };

      # Modules both workstation profiles (orre, orre@cosmic) load after their
      # own leading extras. Order matters to module merging, so each profile
      # keeps its prefix in front of this list.
      workstationModules = [
        # The KiroCrew gateway (./kirocrew-service.nix and
        # ./kirocrew-agents-workstation.nix) is off the workstations for now;
        # re-add both here to bring it back. The checks still cover it.
        ./pasta-service.nix
        ./vault-drive-export.nix
        sops-nix.homeManagerModules.sops
        ./sops.nix
        {
          kirocrew = {
            enable = true;
            role = "workstation";
            # Pin the daily source-update timer to the same release the
            # headless hosts run (./kirocrew-source-tag.nix).
            sourceTag = kirocrewSourceTag;
          };
        }
      ];

      # Shared Home Manager module set for all KiroCrew NixOS outputs.
      # Imported by VM, EC2, and AMI — keeps them in sync so adding/removing
      # a KiroCrew module means editing one place.
      kirocrewModules = [
        ./home.nix
        ./packages/kiro.nix
        ./kirocrew-config.nix
        ./kirocrew-service.nix
        ./pasta-service.nix
        sops-nix.homeManagerModules.sops
        ./sops.nix
        # These outputs run home-manager under NixOS, not on a generic distro.
        { targets.genericLinux.enable = false; }
      ];

      # Pinned KiroCrew release, shared by the workstation and headless outputs
      # so every host builds the same immutable tag. Bump the one file to
      # upgrade. See ./kirocrew-source-tag.nix for the rationale.
      kirocrewSourceTag = import ./kirocrew-source-tag.nix;
    in
    {
      # Export custom libraries
      lib = { };

      # Export Home Manager modules for reuse
      homeModules = {
        default = ./home.nix;
        kiro = ./packages/kiro.nix;
      };

      # NixOS modules (reusable)
      nixosModules = {
        kirocrew = ./nixos/kirocrew.nix;
      };

      # Home Manager configurations (all generated from ./home.nix via mkHome)
      homeConfigurations = {
        "orre-personal" = mkHome {
          system = "x86_64-linux";
          extraModules = [
            ./packages/kiro.nix
            { readpeak.enable = false; }
          ];
        };

        "orre-work" = self.homeConfigurations.orre;

        # Fedora Silverblue daily driver (GNOME provided by the OS; home-manager is CLI-only)
        "orre" = mkHome {
          system = "x86_64-linux";
          extraModules = [
            ./packages/kiro.nix
            ./packages/claude-desktop.nix
            ./nix-profile-add.nix
          ]
          ++ workstationModules;
        };

        # ARM Linux (EC2 Graviton / ARM workstation)
        "orre@aarch64" = mkHome { system = "aarch64-linux"; };

        # macOS (Apple Silicon)
        "orre@darwin" = mkHome { system = "aarch64-darwin"; };

        # Cosmic Atomic (ostree) VM = base + COSMIC desktop integration
        "orre@cosmic" = mkHome {
          system = "x86_64-linux";
          extraModules = [
            ./cosmic.nix
            ./packages/kiro.nix
          ]
          ++ workstationModules;
        };

        # Devcontainers (VS Code / Codespaces; user is "vscode")
        "devcontainer" = mkHome {
          system = "x86_64-linux";
          username = "vscode";
          homeDirectory = "/home/vscode";
        };
        "devcontainer-arm" = mkHome {
          system = "aarch64-linux";
          username = "vscode";
          homeDirectory = "/home/vscode";
        };
      };

      # Development shells for each system
      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            buildInputs = with pkgs; [
              nixfmt
              nil
              git
            ];
            shellHook = ''
              echo "🚀 Nix development environment loaded"
              echo "Available commands:"
              echo "  - nixfmt: Format Nix files"
              echo "  - nil: Nix language server"
              echo ""
              echo "Quick commands:"
              echo "  - nix flake check: Validate flake"
              echo "  - nix fmt: Format all Nix files"
              echo "  - home-manager switch --flake .: Apply config"
            '';
          };

          # Additional shell for testing configurations
          test = pkgs.mkShell {
            buildInputs = with pkgs; [
              nixfmt
              nil
              git
              nix-tree
              nix-diff
            ];
          };
        }
      );

      # Formatter for 'nix fmt'
      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt);

      # Pre-deploy gate: `nix flake check`, also run by .githooks/pre-push.
      # x86_64-linux only, the one system with a local builder; the other
      # systems' configurations are evaluated, not built, so they need none.
      checks.x86_64-linux =
        let
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
          inherit (nixpkgs) lib;

          # Force full evaluation of a configuration without building it:
          # discarding the string context leaves no build dependency.
          evalCheck =
            name: drvPath: pkgs.writeText "eval-${name}" (builtins.unsafeDiscardStringContext drvPath);

          # kirocrew-ec2 is aarch64 and nothing here can build for it, so
          # re-target it to x86_64 only to build the sops-nix checked manifest,
          # which fails when a secret names a key missing from secrets.yaml.
          ec2OnX86 = self.nixosConfigurations.kirocrew-ec2.extendModules {
            modules = [ { nixpkgs.hostPlatform = lib.mkForce "x86_64-linux"; } ];
          };

          # The workstation profiles no longer import the KiroCrew gateway
          # modules (see workstationModules), so the gateway checks run
          # against orre with them added back.
          orreWithGateway = self.homeConfigurations.orre.extendModules {
            modules = [
              ./kirocrew-service.nix
              ./kirocrew-agents-workstation.nix
            ];
          };

          checkArgs = {
            inherit
              pkgs
              lib
              self
              ec2OnX86
              orreWithGateway
              ;
          };
        in
        lib.mapAttrs' (
          name: hm: lib.nameValuePair "home-${name}" (evalCheck name hm.activationPackage.drvPath)
        ) self.homeConfigurations
        // lib.mapAttrs' (
          name: os: lib.nameValuePair "nixos-${name}" (evalCheck name os.config.system.build.toplevel.drvPath)
        ) self.nixosConfigurations
        # O5: the HM sops-nix module validates secret keys in the manifest's
        # build-time checkPhase, which the context-stripped eval checks never
        # reach. Keeping the ExecStart string context pulls the sops-nix-user
        # script, and with it the checked manifest, into the build.
        // lib.mapAttrs' (
          name: hm:
          lib.nameValuePair "hm-sops-${name}" (
            pkgs.writeText "hm-sops-${name}" (
              toString hm.config.systemd.user.services.sops-nix.Service.ExecStart
            )
          )
        ) (lib.filterAttrs (_: hm: hm.config.systemd.user.services ? sops-nix) self.homeConfigurations)
        # Hand-written checks, one file per area.
        // lib.foldl' (acc: f: acc // import f checkArgs) { } [
          ./checks/home.nix
          ./checks/kirocrew.nix
          ./checks/ec2.nix
          ./checks/nvim.nix
          ./checks/repo.nix
          ./checks/pasta-crg.nix
          ./checks/vault.nix
        ];

      # NixOS system configurations
      #   KiroCrew gateway VM: local QEMU now (`nixos-rebuild build-vm`), EC2 AMI later.
      #   Reuses this repo's ./home.nix with the same specialArgs as mkHome.
      nixosConfigurations.kirocrew = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          ./nixos/kirocrew-host.nix
          ./nixos/kirocrew.nix
          home-manager.nixosModules.home-manager
          {
            home-manager = {
              useUserPackages = true;
              extraSpecialArgs = {
                pkgs-stable = nixpkgs-stable.legacyPackages."x86_64-linux";
                inherit llm-agents;
              };
              users.orre = { ... }: {
                imports = kirocrewModules;
                kirocrew = {
                  enable = true;
                  role = "headless";
                  # Pinned to an immutable release tag (single source of truth:
                  # ./kirocrew-source-tag.nix) so a new upstream release cannot
                  # deploy itself unreviewed. Set to null to follow newest stable.
                  sourceTag = kirocrewSourceTag;
                };
              };
            };
          }
        ];
      };

      # Live-managed EC2 box (aarch64 / Graviton). Launch the official NixOS AMI,
      # then drive it declaratively:
      #   nixos-rebuild switch --flake .#kirocrew-ec2 \
      #     --target-host root@<ip> --build-host root@<ip>
      # The box builds itself (no cross-compile, no heavy local build, no AMI
      # import), and reuses this repo's ./home.nix for the operator user.
      nixosConfigurations.kirocrew-ec2 = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        modules = [
          ./nixos/kirocrew-ec2.nix
          ./nixos/kirocrew.nix
          sops-nix.nixosModules.sops
          home-manager.nixosModules.home-manager
          {
            home-manager = {
              useUserPackages = true;
              extraSpecialArgs = {
                pkgs-stable = nixpkgs-stable.legacyPackages."aarch64-linux";
                inherit llm-agents;
              };
              users.orre = { ... }: {
                imports = kirocrewModules;
                kirocrew = {
                  enable = true;
                  role = "headless";
                  # Pinned to an immutable release tag (single source of truth:
                  # ./kirocrew-source-tag.nix) so a new upstream release cannot
                  # deploy itself unreviewed. Set to null to follow newest stable.
                  sourceTag = kirocrewSourceTag;
                };
              };
            };
          }
        ];
      };

      # EC2 AMI image built from the SAME container + home modules as the local
      # VM (nixos-generators, amazon format). Swaps kirocrew-host.nix (QEMU) for
      # kirocrew-ec2.nix (key-only SSH; amazon profile supplies boot/rootfs).
      #   Build:  nix build .#packages.x86_64-linux.kirocrew-ami
      #   Then upload + register — see nixos/kirocrew.md.
      packages.x86_64-linux.kirocrew-ami = nixos-generators.nixosGenerate {
        system = "x86_64-linux";
        format = "amazon";
        modules = [
          ./nixos/kirocrew-ec2.nix
          ./nixos/kirocrew.nix
          sops-nix.nixosModules.sops
          home-manager.nixosModules.home-manager
          {
            home-manager = {
              useUserPackages = true;
              extraSpecialArgs = {
                pkgs-stable = nixpkgs-stable.legacyPackages."x86_64-linux";
                inherit llm-agents;
              };
              users.orre = { ... }: {
                imports = kirocrewModules;
                kirocrew = {
                  enable = true;
                  role = "headless";
                  # Pinned to an immutable release tag (single source of truth:
                  # ./kirocrew-source-tag.nix) so a new upstream release cannot
                  # deploy itself unreviewed. Set to null to follow newest stable.
                  sourceTag = kirocrewSourceTag;
                };
              };
            };
          }
        ];
      };

      # EC2 AMI for Graviton (aarch64). This is the target for the secure workspace.
      #   Build:  nix build .#packages.aarch64-linux.kirocrew-ami
      #   Requires an aarch64 builder (native or remote).
      packages.aarch64-linux.kirocrew-ami = nixos-generators.nixosGenerate {
        system = "aarch64-linux";
        format = "amazon";
        modules = [
          ./nixos/kirocrew-ec2.nix
          ./nixos/kirocrew.nix
          sops-nix.nixosModules.sops
          home-manager.nixosModules.home-manager
          {
            home-manager = {
              useUserPackages = true;
              extraSpecialArgs = {
                pkgs-stable = nixpkgs-stable.legacyPackages."aarch64-linux";
                inherit llm-agents;
              };
              users.orre = { ... }: {
                imports = kirocrewModules;
                kirocrew = {
                  enable = true;
                  role = "headless";
                  # Pinned to an immutable release tag (single source of truth:
                  # ./kirocrew-source-tag.nix) so a new upstream release cannot
                  # deploy itself unreviewed. Set to null to follow newest stable.
                  sourceTag = kirocrewSourceTag;
                };
              };
            };
          }
        ];
      };

      # Templates for bootstrapping new configs
      templates = {
        default = {
          path = ./templates/minimal;
          description = "Minimal Home Manager configuration with flakes";
        };
        minimal = {
          path = ./templates/minimal;
          description = "Minimal Home Manager configuration";
        };
      };

      # Apps for convenient commands
      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${nixpkgs.legacyPackages.${system}.writeShellScript "home-manager-switch" ''
            ${home-manager.packages.${system}.default}/bin/home-manager switch --flake .
          ''}";
        };
        update = {
          type = "app";
          program = "${nixpkgs.legacyPackages.${system}.writeShellScript "update-flake" ''
            nix flake update
            ${home-manager.packages.${system}.default}/bin/home-manager switch --flake .
          ''}";
        };
      });
    };
}
