{
  lib,
  pkgs,
  ...
}: let
  grafanaSecretsDir = "/var/lib/grafana/secrets";
  grafanaAdminPasswordFile = "${grafanaSecretsDir}/admin-password";
  grafanaSecretKeyFile = "${grafanaSecretsDir}/secret-key";
  observability = import ../shared-modules/observability-settings.nix {
    lokiDir = "/var/lib/loki";
    tempoDir = "/var/lib/tempo";
    mimirDir = "/var/lib/mimir";
    tempoOtlp = {
      grpc = "127.0.0.1:4317";
      http = "127.0.0.1:4318";
    };
    # Loki's default.
    lokiWalDiskFullThreshold = 0.9;
  };
in {
  imports = [
    ../hardware/capybara.nix
  ];

  hardware.graphics.enable32Bit = true;

  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.grub.useOSProber = true;

  boot.kernelParams = [
    "video=DP-1:2560x1440@144"
    "video=HDMI-A-1:1920x1080@144"
  ];

  # boot.extraModulePackages = [config.boot.kernelPackages.rtl8821au];

  networking.hostName = "capybara";

  home-manager.users.patrick = {
    machine.laptop = false;
    programs.git.settings.user.signingkey = "AE90453E879DBCFA";
    home.packages = [
      pkgs.steam-run
      pkgs.discord-canary
      pkgs.anki-bin
    ];
  };

  environment.systemPackages = [
    pkgs.git
    pkgs.vim
    pkgs.wget
    pkgs.tmux
    pkgs.home-manager
    pkgs.firefox
  ];

  environment.loginShellInit = ''
    [[ "$(tty)" == /dev/tty1 ]] && sway --unsupported-gpu
  '';

  system.stateVersion = "23.11";
  nix.package = pkgs.nixVersions.latest;

  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
  };

  # --- Observability: local full LGTM stack on 127.0.0.1 -------------------

  services.loki = {
    enable = true;
    configuration = observability.loki;
  };

  services.tempo = {
    enable = true;
    settings = observability.tempo;
  };

  services.mimir = {
    enable = true;
    configuration = observability.mimir;
  };

  services.prometheus.exporters.node = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = 9100;
  };

  services.alloy = {
    enable = true;
    extraFlags = ["--server.http.listen-addr=127.0.0.1:12345" "--disable-reporting"];
  };

  environment.etc."alloy/config.alloy".text = ''
    // --- metrics: scrape local services, remote_write to Mimir -----------
    prometheus.remote_write "mimir" {
      endpoint {
        url = "http://127.0.0.1:9009/api/v1/push"
      }
    }

    prometheus.scrape "self" {
      targets = [
        {"__address__" = "127.0.0.1:3000",  "job" = "grafana"},
        {"__address__" = "127.0.0.1:3100",  "job" = "loki"},
        {"__address__" = "127.0.0.1:3200",  "job" = "tempo"},
        {"__address__" = "127.0.0.1:9009",  "job" = "mimir"},
        {"__address__" = "127.0.0.1:12345", "job" = "alloy"},
        {"__address__" = "127.0.0.1:9100",  "job" = "node"},
      ]
      forward_to      = [prometheus.remote_write.mimir.receiver]
      scrape_interval = "60s"
    }

    // --- logs: tail systemd-journal, forward to Loki ---------------------
    loki.write "loki" {
      endpoint {
        url = "http://127.0.0.1:3100/loki/api/v1/push"
      }
    }

    loki.relabel "journal" {
      forward_to = []
      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label  = "unit"
      }
      rule {
        source_labels = ["__journal__hostname"]
        target_label  = "nodename"
      }
    }

    loki.source.journal "journal" {
      max_age       = "12h"
      labels        = {"job" = "systemd-journal", "host" = "capybara"}
      relabel_rules = loki.relabel.journal.rules
      forward_to    = [loki.write.loki.receiver]
    }
  '';

  services.grafana = {
    enable = true;
    settings = {
      server = {
        http_addr = "127.0.0.1";
        http_port = 3000;
      };
      security = {
        admin_user = "admin";
        admin_password = "$__file{${grafanaAdminPasswordFile}}";
        secret_key = "$__file{${grafanaSecretKeyFile}}";
      };
      analytics.reporting_enabled = false;
      "auth.anonymous".enabled = false;
    };
    provision = {
      enable = true;
      datasources.settings.datasources = [
        {
          name = "Loki";
          type = "loki";
          access = "proxy";
          url = "http://127.0.0.1:3100";
          isDefault = true;
        }
        {
          name = "Mimir";
          type = "prometheus";
          access = "proxy";
          url = "http://127.0.0.1:9009/prometheus";
        }
        {
          name = "Tempo";
          type = "tempo";
          access = "proxy";
          url = "http://127.0.0.1:3200";
        }
      ];
    };
  };

  systemd.services.grafana.preStart = lib.mkBefore ''
    ${pkgs.coreutils}/bin/mkdir -p ${grafanaSecretsDir}
    ${pkgs.coreutils}/bin/chmod 0700 ${grafanaSecretsDir}

    if [[ ! -e ${grafanaAdminPasswordFile} ]]; then
      ${pkgs.openssl}/bin/openssl rand -hex 32 | ${pkgs.coreutils}/bin/tr -d '\n' > ${grafanaAdminPasswordFile}
    fi

    if [[ ! -e ${grafanaSecretKeyFile} ]]; then
      ${pkgs.openssl}/bin/openssl rand -hex 32 | ${pkgs.coreutils}/bin/tr -d '\n' > ${grafanaSecretKeyFile}
    fi

    if [[ "$(${pkgs.coreutils}/bin/id -u)" = 0 ]]; then
      ${pkgs.coreutils}/bin/chown -R grafana:grafana ${grafanaSecretsDir}
    fi

    ${pkgs.coreutils}/bin/chmod 0400 ${grafanaAdminPasswordFile} ${grafanaSecretKeyFile}
  '';

  systemd.tmpfiles.rules = [
    "d ${grafanaSecretsDir} 0700 grafana grafana -"
  ];
}
