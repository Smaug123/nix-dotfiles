{
  lib,
  pkgs,
  ...
}: let
  home = "/Users/patrick";
  stateDir = "${home}/Library/Application Support";

  lokiDir = "${stateDir}/Loki";
  tempoDir = "${stateDir}/Tempo";
  mimirDir = "${stateDir}/Mimir";
  alloyDir = "${stateDir}/Alloy";
  grafanaDir = "${stateDir}/Grafana";
  grafanaSecretsDir = "${grafanaDir}/secrets";
  grafanaAdminPasswordFile = "${grafanaSecretsDir}/admin-password";
  grafanaSecretKeyFile = "${grafanaSecretsDir}/secret-key";

  # Where hosts/darwin.nix's periodic launchd jobs write their logs.
  jobLogDir = "${home}/Library/Logs/periodic-jobs";

  yaml = (pkgs.formats.yaml {}).generate;

  lokiConfig = yaml "loki.yaml" {
    auth_enabled = false;
    server = {
      http_listen_address = "127.0.0.1";
      http_listen_port = 3100;
      grpc_listen_address = "127.0.0.1";
      grpc_listen_port = 9096;
    };
    frontend = {
      address = "127.0.0.1";
      port = 9096;
    };
    common = {
      path_prefix = lokiDir;
      replication_factor = 1;
      # Otherwise memberlist-kv advertises an address auto-detected from en0, which depends on
      # what network the Mac is on; the ring's instance_addr alone doesn't cover it.
      instance_addr = "127.0.0.1";
      ring = {
        kvstore.store = "inmemory";
        instance_addr = "127.0.0.1";
        instance_port = 9096;
        instance_id = "localhost";
      };
      storage.filesystem = {
        chunks_directory = "${lokiDir}/chunks";
        rules_directory = "${lokiDir}/rules";
      };
    };
    # The APFS Data volume is large enough that 90% full can still leave tens of GiB free.
    ingester.wal.disk_full_threshold = 0.99;
    limits_config.volume_enabled = true;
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

  tempoConfig = yaml "tempo.yaml" {
    server = {
      http_listen_address = "127.0.0.1";
      http_listen_port = 3200;
      grpc_listen_address = "127.0.0.1";
      grpc_listen_port = 9097;
    };
    distributor.receivers.otlp.protocols = {
      grpc.endpoint = "127.0.0.1:14317";
      http.endpoint = "127.0.0.1:14318";
    };
    storage.trace = {
      backend = "local";
      local.path = "${tempoDir}/traces";
      wal.path = "${tempoDir}/wal";
    };
    # Tempo 3 defaults each of these to /var/tempo, which a user agent cannot
    # create; the live-store fails to start without them, taking ingest with it.
    live_store = {
      shutdown_marker_dir = "${tempoDir}/live-store/shutdown";
      wal.path = "${tempoDir}/live-store/wal";
    };
    block_builder.wal.path = "${tempoDir}/block-builder/wal";
    backend_scheduler.local_work_path = "${tempoDir}/backend-scheduler";
    # Powers the Explore Traces app's rate()/breakdown queries (TraceQL metrics),
    # which otherwise fail with "error finding generators: empty ring" — the
    # metrics-generator is a separate opt-in component, not enabled by
    # configuring the trace-ingestion path alone. Runs in-process (single
    # `target=all` binary), so it joins the same in-memory ring automatically.
    metrics_generator = {
      registry.external_labels.source = "tempo";
      storage = {
        path = "${tempoDir}/generator/wal";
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

  mimirConfig = yaml "mimir.yaml" {
    target = "all";
    multitenancy_enabled = false;
    activity_tracker.filepath = "${mimirDir}/metrics-activity.log";
    server = {
      http_listen_address = "127.0.0.1";
      http_listen_port = 9009;
      grpc_listen_address = "127.0.0.1";
      grpc_listen_port = 9098;
    };
    common = {
      storage = {
        backend = "filesystem";
        filesystem.dir = "${mimirDir}/data";
      };
    };
    blocks_storage = {
      filesystem.dir = "${mimirDir}/blocks";
      bucket_store.sync_dir = "${mimirDir}/tsdb-sync";
      tsdb.dir = "${mimirDir}/tsdb";
    };
    ruler_storage = {
      backend = "filesystem";
      filesystem.dir = "${mimirDir}/ruler";
    };
    compactor.data_dir = "${mimirDir}/compactor";
    # The querier sends results back to the address the frontend advertises,
    # which defaults to a private-interface IP; gRPC listens on loopback only.
    frontend.address = "127.0.0.1";
    ingester = {
      ring = {
        replication_factor = 1;
        instance_addr = "127.0.0.1";
        kvstore.store = "inmemory";
      };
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
    ruler = {
      # Defaults to ./data-ruler/, relative to launchd's read-only cwd of /.
      rule_path = "${mimirDir}/data-ruler";
      ring = {
        instance_addr = "127.0.0.1";
        kvstore.store = "inmemory";
      };
    };
    # Mimir 3 also starts rings for these; unpinned, they take an address auto-detected
    # from en0, and the querier ring defaults to memberlist.
    querier.ring = {
      instance_addr = "127.0.0.1";
      kvstore.store = "inmemory";
    };
    compactor.sharding_ring = {
      instance_addr = "127.0.0.1";
      kvstore.store = "inmemory";
    };
    usage_stats.enabled = false;
  };

  alloyConfig = pkgs.writeText "config.alloy" ''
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
      ]
      forward_to      = [prometheus.remote_write.mimir.receiver]
      scrape_interval = "15s"
    }

    // --- logs: tail periodic launchd jobs' logs, forward to Loki ----------
    loki.write "loki" {
      endpoint {
        url = "http://127.0.0.1:3100/loki/api/v1/push"
      }
    }

    local.file_match "job_logs" {
      path_targets = [
        {"__path__" = "${jobLogDir}/mbsync-*.log",          "job" = "launchd", "host" = "patrick", "source" = "mbsync"},
        {"__path__" = "${jobLogDir}/backup-calendar.*.log", "job" = "launchd", "host" = "patrick", "source" = "radicale"},
        {"__path__" = "${jobLogDir}/sync-*.log",            "job" = "launchd", "host" = "patrick", "source" = "git-sync"},
      ]
    }

    loki.source.file "job_logs" {
      targets    = local.file_match.job_logs.targets
      forward_to = [loki.write.loki.receiver]
    }

    // --- otlp: receive app telemetry, send traces to Tempo and logs to Loki
    otelcol.exporter.otlp "tempo" {
      client {
        endpoint = "127.0.0.1:14317"

        tls {
          insecure             = true
          insecure_skip_verify = true
        }
      }
    }

    otelcol.exporter.loki "otlp" {
      forward_to = [loki.write.loki.receiver]
    }

    otelcol.processor.attributes "otlp_logs" {
      action {
        key    = "loki.resource.labels"
        action = "insert"
        value  = "service.name, service.namespace"
      }

      output {
        logs = [otelcol.processor.batch.otlp.input]
      }
    }

    otelcol.processor.batch "otlp" {
      output {
        logs   = [otelcol.exporter.loki.otlp.input]
        traces = [otelcol.exporter.otlp.tempo.input]
      }
    }

    otelcol.receiver.otlp "default" {
      grpc {
        endpoint = "127.0.0.1:4317"
      }

      http {
        endpoint = "127.0.0.1:4318"
      }

      output {
        logs   = [otelcol.processor.attributes.otlp_logs.input]
        traces = [otelcol.processor.batch.otlp.input]
      }
    }
  '';

  grafanaIni = pkgs.writeText "grafana.ini" ''
    [server]
    http_addr = 127.0.0.1
    http_port = 3000

    [paths]
    data         = ${grafanaDir}/data
    logs         = ${grafanaDir}/logs
    plugins      = ${grafanaDir}/plugins
    provisioning = ${grafanaProvisioning}

    [security]
    admin_user     = admin
    admin_password = $__file{${grafanaAdminPasswordFile}}
    secret_key     = $__file{${grafanaSecretKeyFile}}

    [analytics]
    reporting_enabled = false

    [auth.anonymous]
    enabled = false
  '';

  datasourcesYaml = pkgs.writeText "lgtm-datasources.yaml" ''
    apiVersion: 1
    datasources:
      - name: Loki
        type: loki
        access: proxy
        url: http://127.0.0.1:3100
        isDefault: true
        jsonData:
          httpHeaderName1: X-Scope-OrgID
        secureJsonData:
          httpHeaderValue1: fake
      - name: Mimir
        type: prometheus
        access: proxy
        url: http://127.0.0.1:9009/prometheus
      - name: Tempo
        # The Determinate Nix dashboard refers to its datasource by this uid.
        uid: tempo
        type: tempo
        access: proxy
        url: http://127.0.0.1:3200
  '';

  # From the example accompanying
  # https://determinate.systems/blog/determinate-nix-opentelemetry-grafana/ ;
  # its panels are TraceQL queries against the datasource with uid `tempo`.
  determinateNixDashboard = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/DeterminateSystems/determinate-nix-opentelemetry-grafana-example/d6bad2dd6ae2965157e79c6fd19e29e0a97e9f2e/config/grafana/provisioning/dashboards/nix.json";
    hash = "sha256-4sQAr8RSUGLId6j2diUtKS9aCIPN8UxPukIpJhoKpvs=";
  };

  # The file provider wants a directory; copy rather than linkFarm so Grafana needn't follow symlinks.
  dashboardsDir = pkgs.runCommand "lgtm-dashboards" {} ''
    mkdir $out
    cp ${determinateNixDashboard} $out/determinate-nix.json
  '';

  dashboardProviderYaml = pkgs.writeText "lgtm-dashboard-provider.yaml" ''
    apiVersion: 1
    providers:
      - name: lgtm
        type: file
        disableDeletion: true
        allowUiUpdates: false
        options:
          path: ${dashboardsDir}
  '';

  # Grafana only reads its provisioning directory, so it can live in the store.
  # It logs an error at startup for each of plugins/ and alerting/ that is missing, so those exist, empty.
  grafanaProvisioning = pkgs.runCommand "lgtm-grafana-provisioning" {} ''
    mkdir -p $out/datasources $out/dashboards $out/plugins $out/alerting
    cp ${datasourcesYaml} $out/datasources/lgtm.yaml
    cp ${dashboardProviderYaml} $out/dashboards/lgtm.yaml
  '';

  # Creates the secret file named by $1, unless it already exists, with fresh random contents.
  # The file appears fully written or not at all, and an existing secret is never replaced.
  createSecret = pkgs.writeShellApplication {
    name = "create-secret";
    runtimeInputs = [pkgs.coreutils pkgs.openssl];
    text = ''
      target=$1
      if [ -e "$target" ]; then
        exit 0
      fi
      umask 077
      tmp=$(mktemp "$(dirname -- "$target")/.new.XXXXXX")
      trap 'rm -f -- "$tmp"' EXIT
      openssl rand -hex 32 | tr -d '\n' > "$tmp"
      chmod 400 "$tmp"
      # link(2) fails rather than replace an existing file; a concurrent creator that loses the
      # race keeps the winner's secret.
      ln -T -- "$tmp" "$target" || [ -e "$target" ]
    '';
  };

  # Each agent prepares only the state it owns, then becomes its service.
  agent = {
    name,
    dirs,
    setup ? "",
    exec,
  }: let
    start = pkgs.writeShellApplication {
      name = "${name}-start";
      runtimeInputs = [pkgs.coreutils];
      text = ''
        mkdir -p ${lib.escapeShellArgs dirs}
        ${setup}
        exec ${exec}
      '';
    };
  in {
    command = "${lib.getExe start} > /tmp/${name}.log 2>&1";
    serviceConfig = {
      KeepAlive = true;
      RunAtLoad = true;
    };
  };
in {
  # Have Determinate Nix (both the daemon and the CLI, which each read this file) send OpenTelemetry
  # traces to Alloy's OTLP/HTTP receiver, which forwards them to Tempo. Merged with the lines that
  # rosetta-builder.nix contributes. The daemon reads this only at startup:
  #   sudo launchctl kickstart -k system/systems.determinate.nix-daemon
  environment.etc."nix/nix.custom.conf".text = ''
    otlp = true
    otlp-endpoint = http://127.0.0.1:4318
  '';

  launchd.user.agents = {
    loki = agent {
      name = "loki";
      dirs = ["${lokiDir}/chunks" "${lokiDir}/rules"];
      exec = "${pkgs.grafana-loki}/bin/loki -config.file=${lokiConfig}";
    };

    tempo = agent {
      name = "tempo";
      dirs = ["${tempoDir}/traces" "${tempoDir}/wal" "${tempoDir}/generator/wal"];
      exec = "${pkgs.tempo}/bin/tempo --config.file=${tempoConfig}";
    };

    mimir = agent {
      name = "mimir";
      dirs = map (d: "${mimirDir}/${d}") ["data" "blocks" "tsdb-sync" "tsdb" "ruler" "compactor"];
      exec = "${pkgs.mimir}/bin/mimir --config.file=${mimirConfig}";
    };

    alloy = agent {
      name = "alloy";
      dirs = [alloyDir];
      exec = "${pkgs.grafana-alloy}/bin/alloy run ${alloyConfig} --server.http.listen-addr=127.0.0.1:12345 --storage.path=${lib.escapeShellArg alloyDir}";
    };

    grafana = agent {
      name = "grafana";
      dirs = ["${grafanaDir}/data" "${grafanaDir}/logs" "${grafanaDir}/plugins" grafanaSecretsDir];
      setup = ''
        chmod 700 ${lib.escapeShellArg grafanaSecretsDir}
        ${lib.getExe createSecret} ${lib.escapeShellArg grafanaAdminPasswordFile}
        ${lib.getExe createSecret} ${lib.escapeShellArg grafanaSecretKeyFile}
      '';
      exec = "${pkgs.grafana}/bin/grafana server -homepath ${pkgs.grafana}/share/grafana -config ${grafanaIni}";
    };
  };
}
