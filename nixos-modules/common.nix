# Settings shared by every NixOS host.
{pkgs, ...}: {
  nixpkgs.config.allowUnfree = true;

  hardware.graphics.enable = true;
  hardware.bluetooth.enable = true;

  boot.loader.systemd-boot.enable = true;
  # Keep the ESP from filling up; older generations remain reachable via
  # `nixos-rebuild switch --rollback` until GC removes them (see nix.gc below).
  boot.loader.systemd-boot.configurationLimit = 10;

  networking.networkmanager.enable = true;

  time.timeZone = "Europe/London";

  programs.sway.enable = true;
  programs.zsh.enable = true;

  # TODO: work out secrets management for password, then set mutableUsers to false
  users.mutableUsers = true;
  users.users.patrick = {
    isNormalUser = true;
    # `programs.zsh.enable` alone doesn't change the login shell; NixOS defaults to Bash.
    shell = pkgs.zsh;
    extraGroups = ["wheel" "networkmanager"];
  };

  services.openssh.enable = true;

  nix.settings.experimental-features = ["nix-command" "flakes" "ca-derivations"];

  nix.gc.automatic = true;
  # Without this, every old system/profile generation stays a GC root forever.
  nix.gc.options = "--delete-older-than 30d";
  nix.extraOptions = ''
    auto-optimise-store = true
    max-jobs = auto
    keep-outputs = true
    keep-derivations = true
  '';
}
