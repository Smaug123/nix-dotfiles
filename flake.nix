{
  description = "Patrick's Darwin Nix setup";

  inputs = {
    nixpkgs = {
      url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    };
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    darwin = {
      url = "github:lnl7/nix-darwin/master";
      # url = "github:Smaug123/nix-darwin/extract";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    apple-silicon = {
      url = "github:tpwrules/nixos-apple-silicon";
    };
  };

  outputs = inputs @ {
    self,
    darwin,
    nixpkgs,
    home-manager,
    apple-silicon,
    ...
  }: let
    config = {
      # contentAddressedByDefault = true;
      allowUnfree = true;
    };
    systems = ["aarch64-darwin" "aarch64-linux" "x86_64-linux"];
    # Share the complete module list with VM tests, so they exercise the deployed configuration.
    nixosHostModules = hostModules:
      hostModules
      ++ [
        ./nixos-modules/common.nix
        ./nixos-modules/user-groups-exist.nix
        home-manager.nixosModules.home-manager
        (import ./shared-modules/claude-code.nix {username = "patrick";})
        {
          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
          home-manager.users.patrick.imports = [./home-manager/linux.nix ./home-manager/home.nix];
        }
      ];
    nixosHost = hostModules:
      nixpkgs.lib.nixosSystem {
        modules = nixosHostModules hostModules;
      };
  in {
    nixosConfigurations = {
      capybara = nixosHost [./hosts/capybara.nix];
      earthworm = nixosHost [./hosts/earthworm.nix apple-silicon.nixosModules.default];
    };
    darwinConfigurations = {
      patrick = darwin.lib.darwinSystem {
        modules = [
          ./hosts/darwin.nix
          {
            system.configurationRevision = self.rev or self.dirtyRev or null;
          }
          home-manager.darwinModules.home-manager
          (import ./shared-modules/claude-code.nix {username = "patrick";})
          {
            home-manager.useGlobalPkgs = true;
            home-manager.useUserPackages = true;
            home-manager.users.patrick.imports = [./home-manager/darwin.nix ./home-manager/home.nix];
          }
        ];
      };
    };
    checks = let
      waybar = host:
        import ./tests/waybar.nix {
          inherit (host) pkgs;
          home = host.config.home-manager.users.patrick;
        };
      fmt-check = system: let
        pkgs = import nixpkgs {inherit config system;};
      in
        pkgs.stdenvNoCC.mkDerivation {
          name = "fmt-check";
          src = ./.;
          nativeBuildInputs = [pkgs.alejandra pkgs.shellcheck pkgs.shfmt pkgs.stylua];
          checkPhase = ''
            find . -type f -name '*.sh' | xargs shfmt -d -s -i 2 -ci
            alejandra -c .
            find . -type f -name '*.sh' -exec shellcheck -x {} +
            find . -type f -name '*.lua' -exec stylua --check {} +
          '';
          installPhase = "mkdir $out";
          dontBuild = true;
          doCheck = true;
        };
      # mutt-oauth2.py is Gmail's PassCmd: its stdout is the password, and its stderr ends up in a
      # log shipped to Loki. Exercise redaction, concurrent refreshes and interrupted writes
      # with a canned token endpoint and disposable files.
      mutt-oauth2 = system: let
        pkgs = import nixpkgs {inherit config system;};
      in
        pkgs.runCommand "mutt-oauth2-test" {} ''
          mkdir work
          ${pkgs.python3}/bin/python3 -I ${./home-manager/modules/mail/mutt-oauth2-test.py} \
            ${./home-manager/modules/mail/mutt-oauth2.py} work
          mkdir $out
        '';
      # Property tests for the script that mounts the Nix-managed Rider settings layer.
      rider-inject-layer = system: let
        pkgs = import nixpkgs {inherit config system;};
      in
        pkgs.runCommand "rider-inject-layer-test" {
          nativeBuildInputs = [(pkgs.python3.withPackages (ps: [ps.hypothesis]))];
        } ''
          python3 -I ${./home-manager/rider/inject_layer_test.py} ${./home-manager/rider/inject_layer.py} >/dev/null
          mkdir $out
        '';
      # Exhaustive test of ./nixos-modules/user-groups-exist.nix: one user for every
      # combination of (declared) primary group and extra groups drawn from a small universe,
      # all evaluated in a single NixOS configuration. The oracle says an extraGroups entry
      # should fail exactly when its group isn't declared. (Undeclared primary groups are
      # already rejected by NixOS itself.) The work happens at evaluation time, so this
      # is checked for every system by `nix flake check --all-systems`.
      user-groups-exist = system: let
        pkgs = import nixpkgs {inherit config system;};
        lib = nixpkgs.lib;
        # "wheel" and "users" are declared by NixOS itself; "declared" by the test config.
        declared = ["wheel" "users" "declared"];
        universe = ["wheel" "declared" "missing1" "missing2"];
        subsets = lib.foldr (x: acc: acc ++ map (s: [x] ++ s) acc) [[]] universe;
        primaries = ["users" "declared"];
        cases =
          lib.imap0 (i: c: c // {user = "u${toString i}";})
          (lib.concatMap (group: map (extraGroups: {inherit group extraGroups;}) subsets) primaries);
        eval = lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            ./nixos-modules/user-groups-exist.nix
            {
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "/dev/null";
                fsType = "ext4";
              };
              system.stateVersion = "25.11";
              users.groups.declared = {};
              users.users = lib.listToAttrs (map (c: {
                  name = c.user;
                  value = {
                    isNormalUser = true;
                    inherit (c) group extraGroups;
                  };
                })
                cases);
            }
          ];
        };
        failed = map (a: a.message) (lib.filter (a: !a.assertion) eval.config.assertions);
        expected =
          lib.concatMap (c:
            map (group: {
              inherit (c) user;
              inherit group;
            }) (lib.filter (g: !lib.elem g declared) c.extraGroups))
          cases;
        mentions = e: m: lib.hasInfix "users.users.${e.user}.extraGroups " m && lib.hasInfix "‘${e.group}’" m;
        unmatched = lib.filter (e: lib.length (lib.filter (mentions e) failed) != 1) expected;
      in
        assert lib.assertMsg (lib.length cases == 32) "expected 32 cases, got ${toString (lib.length cases)}";
        assert lib.assertMsg (unmatched == [])
        "user-groups-exist: these expected failures did not each match exactly one failed assertion: ${builtins.toJSON unmatched}\nFailed assertions were: ${builtins.toJSON failed}";
        assert lib.assertMsg (lib.length failed == lib.length expected)
        "user-groups-exist: expected ${toString (lib.length expected)} failed assertions, got ${toString (lib.length failed)}: ${builtins.toJSON failed}";
          pkgs.runCommand "user-groups-exist" {} "mkdir $out";
    in
      builtins.listToAttrs (builtins.map (system: {
          name = system;
          value =
            {
              dotnet-test-debugger = import ./tests/dotnet-test-debugger.nix {
                pkgs = import nixpkgs {inherit config system;};
              };
              fmt-check = fmt-check system;
              format-json = let
                pkgs = import nixpkgs {inherit config system;};
                home = import ./home-manager/home.nix {inherit pkgs;};
                init = pkgs.writeText "init.lua" home.programs.neovim.initLua;
              in
                pkgs.runCommand "format-json-test" {nativeBuildInputs = [pkgs.neovim-unwrapped pkgs.python3];} ''
                  export HOME=$TMPDIR
                  nvim --headless -u NONE -i NONE -l ${./tests/format-json.lua} ${init}
                  mkdir "$out"
                '';
              fsautocomplete =
                (import ./home-manager/fsautocomplete.nix {
                  pkgs = import nixpkgs {inherit config system;};
                }).smokeTest;
              grafana-secrets = import ./tests/grafana-secrets.nix {
                pkgs = import nixpkgs {inherit config system;};
              };
              mutt-oauth2 = mutt-oauth2 system;
              nuget-picker = let
                pkgs = import nixpkgs {inherit config system;};
              in
                pkgs.runCommand "nuget-picker-test" {} ''
                  export HOME=$TMPDIR
                  ${pkgs.neovim-unwrapped}/bin/nvim --headless -u NONE -i NONE -l ${./tests/nuget-picker.lua} ${./home-manager/nvim/dotnet.lua}
                  mkdir "$out"
                '';
              rider-inject-layer = rider-inject-layer system;
              roslyn = import ./tests/roslyn.nix {
                pkgs = import nixpkgs {inherit config system;};
              };
              user-groups-exist = user-groups-exist system;
              venv-discovery = let
                pkgs = import nixpkgs {inherit config system;};
                home = import ./home-manager/home.nix {inherit pkgs;};
                selector =
                  pkgs.lib.findFirst (p: (p.plugin.pname or "") == "venv-selector.nvim")
                  (throw "venv-selector.nvim missing")
                  home.programs.neovim.plugins;
              in
                pkgs.runCommand "venv-discovery-test" {nativeBuildInputs = [pkgs.neovim-unwrapped pkgs.fd pkgs.python3];} ''
                  export HOME=$TMPDIR
                  nvim --headless -u NONE -i NONE -l ${./tests/venv-discovery.lua} \
                    ${selector.plugin} ${./home-manager/nvim/venv-selector.lua}
                  mkdir "$out"
                '';
            }
            // nixpkgs.lib.optionalAttrs (system == "aarch64-darwin") {
              logging-outages = import ./tests/logging-outages.nix {host = self.darwinConfigurations.patrick;};
              whisper =
                (import ./home-manager/whisper.nix {
                  pkgs = self.darwinConfigurations.patrick.pkgs;
                }).smokeTest;
            }
            // nixpkgs.lib.optionalAttrs (system == "aarch64-linux") {
              waybar = waybar self.nixosConfigurations.earthworm;
            }
            // nixpkgs.lib.optionalAttrs (system == "x86_64-linux") {
              waybar = waybar self.nixosConfigurations.capybara;
              capybara-vm = import ./tests/capybara-vm.nix {
                pkgs = import nixpkgs {inherit config system;};
                modules = nixosHostModules [./hosts/capybara.nix];
              };
            };
        })
        systems);
    devShells = let
      devShell = system: (
        let
          pkgs = import nixpkgs {inherit config system;};
        in {
          default = pkgs.mkShell {
            buildInputs = [pkgs.alejandra pkgs.shellcheck pkgs.stylua pkgs.codex pkgs.claude-code];
          };
        }
      );
    in
      builtins.listToAttrs (builtins.map (system: {
          name = system;
          value = devShell system;
        })
        systems);
  };
}
