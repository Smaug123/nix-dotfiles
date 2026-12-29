{
  config,
  lib,
  pkgs,
  ...
}: {
  # Deliberately no default: each host must say what hardware it has.
  options.machine.laptop = lib.mkOption {
    type = lib.types.bool;
    description = "Whether this machine has a battery and a built-in backlit display, so waybar should show them.";
  };

  config.home.packages = [pkgs.firefox pkgs.wl-clipboard];

  config.wayland.windowManager.sway = {
    enable = true;
    config = {
      focus = {followMouse = false;};
      modifier = "Mod4";
      terminal = "${pkgs.ghostty}/bin/ghostty";
      menu = "${pkgs.fuzzel}/bin/fuzzel";
      window = {border = 5;};
      bars = [
        {command = "${config.programs.waybar.package}/bin/waybar";}
      ];
    };
    extraConfig = builtins.replaceStrings ["@@WL-COPY@@" "@@GRIM@@" "@@SLURP@@" "@@WPCTL@@"] ["${pkgs.wl-clipboard}/bin/wl-copy" "${pkgs.grim}/bin/grim" "${pkgs.slurp}/bin/slurp" "${pkgs.wireplumber}/bin/wpctl"] (builtins.readFile ./sway.conf);
  };

  # Waybar's MPRIS module follows the active player through this session service.
  config.services.playerctld.enable = true;

  config.programs.waybar = {
    enable = true;
    # 0.16.0 leaves the last playing label visible when a player stops but stays on D-Bus.
    # https://github.com/Alexays/Waybar/pull/5504
    package = lib.mkIf (pkgs.waybar.version == "0.16.0") (pkgs.waybar.overrideAttrs (old: {
      patches =
        (old.patches or [])
        ++ [
          (pkgs.fetchpatch {
            url = "https://github.com/Alexays/Waybar/commit/71bc7878fd66f6fadfda5ebe2d988f6948b9de9b.patch";
            hash = "sha256-stdy+58YpCgZkgnhXrLMQEq/1YIaZpvF/foRIzmLpoE=";
          })
        ];
    }));
    settings = {
      "bar-0" = {
        position = "bottom";
        layer = "top";
        height = 34;
        spacing = 8;
        modules-left = ["sway/workspaces" "sway/mode" "sway/scratchpad" "mpris"];
        modules-center = ["sway/window"];
        modules-right = lib.concatLists [
          ["idle_inhibitor" "pulseaudio" "network" "cpu" "memory" "temperature"]
          (lib.optional config.machine.laptop "backlight")
          # Sway reports the layout. Waybar's keyboard-state requires raw input access.
          ["sway/language"]
          (lib.optional config.machine.laptop "battery")
          ["clock" "tray" "custom/power"]
        ];

        "sway/mode" = {
          "format" = "<span style=\"italic\">{}</span>";
        };
        "sway/scratchpad" = {
          "format" = "{icon} {count}";
          "show-empty" = false;
          "format-icons" = ["" ""];
          "tooltip" = true;
          "tooltip-format" = "{app}: {title}";
        };
        "idle_inhibitor" = {
          "format" = "{icon}";
          "format-icons" = {
            "activated" = "";
            "deactivated" = "";
          };
        };

        "tray" = {
          "spacing" = 20;
        };
        "clock" = {
          "tooltip-format" = "<big>{:%Y %B}</big>\n<tt><small>{calendar}</small></tt>";
          "format" = "{:%Y-%m-%d %H:%M:%S}";
          "interval" = 1;
        };
        "cpu" = {
          "format" = "{usage}% ";
          "tooltip" = false;
        };
        "memory" = {
          "format" = "{}% ";
        };
        "temperature" = {
          "critical-threshold" = 80;
          "format" = "{temperatureC}°C {icon}";
          "format-icons" = ["" "" ""];
        };
        "backlight" = {
          "format" = "{percent}% {icon}";
          "format-icons" = ["" "" "" "" "" "" "" "" ""];
        };
        "battery" = {
          "states" = {
            "warning" = 30;
            "critical" = 15;
          };
          "format" = "{capacity}% {icon}";
          "format-full" = "{capacity}% {icon}";
          "format-charging" = "{capacity}% ";
          "format-plugged" = "{capacity}% ";
          "format-alt" = "{time} {icon}";
          "format-icons" = ["" "" "" "" ""];
        };
        "network" = {
          "format-wifi" = "{essid} ({signalStrength}%) ";
          "format-ethernet" = "{bandwidthDownBytes}/{bandwidthUpBytes} ";
          "interval" = 5;
          "tooltip-format" = "{ifname} via {gwaddr} ";
          "format-linked" = "{ifname} (No IP) ";
          "format-disconnected" = "Disconnected ⚠";
          "format-alt" = "{ifname}: {ipaddr}/{cidr}";
        };
        "pulseaudio" = {
          "format" = "{volume}% {icon} {format_source}";
          "format-bluetooth" = "{volume}% {icon} {format_source}";
          "format-bluetooth-muted" = " {icon} {format_source}";
          "format-muted" = " {format_source}";
          "format-source" = "{volume}% ";
          "format-source-muted" = "";
          "format-icons" = {
            "headphone" = "";
            "hands-free" = "";
            "headset" = "";
            "phone" = "";
            "portable" = "";
            "car" = "";
            "default" = ["" "" ""];
          };
          "on-click" = "${pkgs.pavucontrol}/bin/pavucontrol";
        };
        "mpris" = {
          "format" = "{player_icon} {status_icon} {dynamic}";
          "dynamic-order" = ["artist" "title"];
          "max-length" = 40;
          "player-icons" = {
            "spotify" = "";
            "default" = "🎜";
          };
          "status-icons" = {
            "playing" = "";
            "paused" = "";
          };
        };
        "custom/power" = {
          "format" = "⏻ ";
          "tooltip" = false;
          "menu" = "on-click";
          "menu-file" = ./modules/waybar/power_menu.xml;
          "menu-actions" = {
            "shutdown" = "shutdown now";
            "reboot" = "reboot";
            "suspend" = "systemctl suspend";
          };
        };
      };
    };

    style = ''
      * {
        font-family: FontAwesome, Roboto, Helvetica, Arial, sans-serif;
        font-size: 13px;
      }
    '';
  };

  config.services.gpg-agent = {
    enable = pkgs.stdenv.hostPlatform.isLinux;
    # pinentry-qt pops up a GUI dialog under Wayland, and falls back to curses on a bare TTY.
    pinentry.package = pkgs.pinentry-qt;
    # Cache the passphrase effectively forever (~400 days), like pinentry-mac + Keychain on Darwin.
    # defaultCacheTtl is reset on every use; maxCacheTtl is a hard cap counted from first entry.
    defaultCacheTtl = 34560000;
    maxCacheTtl = 34560000;
  };

  config.services.swayidle = {
    enable = true;
    timeouts = [
      {
        timeout = 600;
        command = "${pkgs.sway}/bin/swaymsg 'output * power off'";
        resumeCommand = "${pkgs.sway}/bin/swaymsg 'output * power on'";
      }
    ];
  };
}
