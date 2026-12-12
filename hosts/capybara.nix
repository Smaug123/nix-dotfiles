{
  lib,
  pkgs,
  ...
}: let
  grafanaSecretsDir = "/var/lib/grafana/secrets";
  grafanaAdminPasswordFile = "${grafanaSecretsDir}/admin-password";
  grafanaSecretKeyFile = "${grafanaSecretsDir}/secret-key";
in {
  nixpkgs.config.allowUnfree = true;
  imports = [
    ../hardware/capybara.nix
  ];

  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  hardware.bluetooth.enable = true;

  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.grub.useOSProber = true;

  boot.kernelParams = [
    "video=DP-1:2560x1440@144"
    "video=HDMI-A-1:1920x1080@144"
  ];

  # boot.extraModulePackages = [config.boot.kernelPackages.rtl8821au];

  networking = {
    hostName = "capybara";
    networkmanager.enable = true;
  };

  time.timeZone = "Europe/London";

  programs.sway.enable = true;
  programs.zsh.enable = true;

  # TODO: work out secrets management for password, then set mutableUsers to false
  users.mutableUsers = true;
  users.users.patrick = {
    isNormalUser = true;
    extraGroups = ["wheel" "networkmanager"];
  };

  home-manager.users.patrick = {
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

  services.openssh.enable = true;

  system.stateVersion = "23.11";
  nix.settings.experimental-features = ["nix-command" "flakes" "ca-derivations"];
  nix.package = pkgs.nixVersions.latest;

  nix.gc.automatic = true;
  nix.extraOptions = ''
    auto-optimise-store = true
    max-jobs = auto
    keep-outputs = true
    keep-derivations = true
  '';

  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
  };

  # --- Observability: local full LGTM stack on 127.0.0.1 -------------------

  services.loki = {
    enable = true;
    configuration = {
      auth_enabled = false;
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = 3100;
        grpc_listen_address = "127.0.0.1";
        grpc_listen_port = 9096;
      };
      common = {
        path_prefix = "/var/lib/loki";
        replication_factor = 1;
        # Otherwise the address is auto-detected from eth0/en0/lo, none of which is usable here.
        # The ring setting alone isn't enough: memberlist-kv still auto-detects unless this is
        # set, and at boot lo can briefly lack an address while NetworkManager takes it over.
        instance_addr = "127.0.0.1";
        ring = {
          kvstore.store = "inmemory";
          instance_addr = "127.0.0.1";
        };
        storage.filesystem = {
          chunks_directory = "/var/lib/loki/chunks";
          rules_directory = "/var/lib/loki/rules";
        };
      };
      # Otherwise the querier sends results back to the frontend on an auto-detected LAN
      # address, but gRPC only listens on 127.0.0.1, so every query hangs.
      frontend.address = "127.0.0.1";
      schema_config.configs = [
        {
          from = "2024-01-01";
          store = "tsdb";
          object_store = "filesystem";
          schema = "v13";
          index = {
            prefix = "index_";
            period = "24h";
          };
        }
      ];
      analytics.reporting_enabled = false;
    };
  };

  services.tempo = {
    enable = true;
    settings = {
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = 3200;
        grpc_listen_address = "127.0.0.1";
        grpc_listen_port = 9097;
      };
      distributor.receivers.otlp.protocols = {
        grpc.endpoint = "127.0.0.1:4317";
        http.endpoint = "127.0.0.1:4318";
      };
      # Tempo 3 defaults these to /var/tempo, which the sandboxed unit can't write to.
      live_store = {
        wal.path = "/var/lib/tempo/live-store/traces";
        shutdown_marker_dir = "/var/lib/tempo/live-store/shutdown-marker";
      };
      backend_scheduler.local_work_path = "/var/lib/tempo/backend-scheduler";
      storage.trace = {
        backend = "local";
        local.path = "/var/lib/tempo/traces";
        wal.path = "/var/lib/tempo/wal";
      };
      # Powers the Explore Traces app's rate()/breakdown queries (TraceQL metrics),
      # which otherwise fail with "error finding generators: empty ring" — the
      # metrics-generator is a separate opt-in component, not enabled by
      # configuring the trace-ingestion path alone. Runs in-process (single
      # `target=all` binary), so it joins the same in-memory ring automatically.
      metrics_generator = {
        registry.external_labels.source = "tempo";
        storage = {
          path = "/var/lib/tempo/generator/wal";
          remote_write = [
            {
              url = "http://127.0.0.1:9009/api/v1/push";
              send_exemplars = true;
            }
          ];
        };
      };
      overrides.defaults.metrics_generator.processors = ["service-graphs" "span-metrics"];
      usage_report.reporting_enabled = false;
    };
  };

  services.mimir = {
    enable = true;
    configuration = {
      target = "all";
      multitenancy_enabled = false;
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = 9009;
        grpc_listen_address = "127.0.0.1";
        grpc_listen_port = 9098;
      };
      common = {
        storage = {
          backend = "filesystem";
          filesystem.dir = "/var/lib/mimir/data";
        };
      };
      blocks_storage = {
        filesystem.dir = "/var/lib/mimir/blocks";
        bucket_store.sync_dir = "/var/lib/mimir/tsdb-sync";
        tsdb.dir = "/var/lib/mimir/tsdb";
      };
      ruler_storage = {
        backend = "filesystem";
        filesystem.dir = "/var/lib/mimir/ruler";
      };
      compactor.data_dir = "/var/lib/mimir/compactor";
      # Both default to paths relative to the working directory, which systemd sets to
      # /var/lib/mimir; spelt out, they no longer depend on that.
      activity_tracker.filepath = "/var/lib/mimir/metrics-activity.log";
      ruler.rule_path = "/var/lib/mimir/data-ruler";
      ingester.ring = {
        replication_factor = 1;
        instance_addr = "127.0.0.1";
        kvstore.store = "inmemory";
      };
      distributor.ring = {
        instance_addr = "127.0.0.1";
        kvstore.store = "inmemory";
      };
      store_gateway.sharding_ring = {
        replication_factor = 1;
        instance_addr = "127.0.0.1";
        kvstore.store = "inmemory";
      };
      ruler.ring = {
        instance_addr = "127.0.0.1";
        kvstore.store = "inmemory";
      };
      # Mimir 3 also starts rings for these; unpinned, they fail at boot looking for
      # an address on eth0/en0 (and the querier ring defaults to memberlist).
      querier.ring = {
        instance_addr = "127.0.0.1";
        kvstore.store = "inmemory";
      };
      compactor.sharding_ring = {
        instance_addr = "127.0.0.1";
        kvstore.store = "inmemory";
      };
      frontend.address = "127.0.0.1";
      usage_stats.enabled = false;
    };
  };

  services.prometheus.exporters.node = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = 9100;
  };

  services.alloy = {
    enable = true;
    extraFlags = ["--server.http.listen-addr=127.0.0.1:12345"];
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
      scrape_interval = "15s"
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
