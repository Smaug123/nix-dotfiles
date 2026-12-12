{pkgs, ...}: {
  imports = [
    ../hardware/earthworm.nix
  ];

  hardware.asahi.peripheralFirmwareDirectory = ../firmware;
  hardware.asahi = {
    enable = true;
    setupAsahiSound = true;
  };

  services.actkbd = {
    enable = true;
    bindings = [
      {
        keys = [225];
        events = ["key"];
        command = "${pkgs.brightnessctl}/bin/brightnessctl -q -n set +10%";
      }
      {
        keys = [224];
        events = ["key"];
        command = "${pkgs.brightnessctl}/bin/brightnessctl -q -n set 10%-";
      }
      {
        keys = [113];
        events = ["key"];
        command = "${pkgs.alsa-utils}/bin/amixer -q set Master toggle";
      }
      {
        keys = [114];
        events = ["key"];
        command = "${pkgs.alsa-utils}/bin/amixer -q set Master 10- unmute";
      }
      {
        keys = [115];
        events = ["key"];
        command = "${pkgs.alsa-utils}/bin/amixer -q set Master 10+ unmute";
      }
    ];
  };

  boot.loader.efi.canTouchEfiVariables = false;
  boot.extraModprobeConfig = ''
    options hid_apple iso_layout=0
  '';

  networking.hostName = "earthworm";

  home-manager.users.patrick = {
    machine.laptop = true;
    programs.git.settings.user.signingkey = "6E8B1BA1148AD7C9";
  };

  environment.systemPackages = [
    pkgs.brightnessctl
    pkgs.vim
    pkgs.wget
  ];

  environment.loginShellInit = ''
    [[ "$(tty)" == /dev/tty1 ]] && export WLR_RENDER_NO_EXPLICIT_SYNC=1 && sway
  '';

  system.stateVersion = "23.11";
}
