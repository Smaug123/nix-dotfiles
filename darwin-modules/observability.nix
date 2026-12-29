{
  config,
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
  grafanaSecrets = pkgs.callPackage ../shared-modules/grafana-secrets.nix {
    dir = "${grafanaDir}/secrets";
  };

  # Where hosts/darwin.nix's periodic launchd jobs write their logs.
  jobLogDir = "${home}/Library/Logs/periodic-jobs";

  yaml = (pkgs.formats.yaml {}).generate;

  settings = import ../shared-modules/observability-settings.nix {
    inherit lokiDir tempoDir mimirDir;
    # Alloy receives OTLP on the standard ports and forwards traces here.
    tempoOtlp = {
      grpc = "127.0.0.1:14317";
      http = "127.0.0.1:14318";
    };
    # The APFS Data volume is large enough that 90% full can still leave tens of GiB free.
    lokiWalDiskFullThreshold = 0.99;
  };
  # Mimir's local ruler uses <directory>/<tenant>/*.yaml. Its single tenant
  # is "anonymous". Keep the source read-only and the ruler's working copy writable.
  mimirRulesDir = pkgs.runCommand "mimir-rules" {} ''
    mkdir -p "$out/anonymous"
    cp ${yaml "rules.yaml" {groups = config.lgtm.mimirRuleGroups;}} "$out/anonymous/rules.yaml"
  '';
  lokiConfig = yaml "loki.yaml" (lib.recursiveUpdate settings.loki {
    server.log_level = "warn";
  });
  tempoConfig = yaml "tempo.yaml" settings.tempo;
  mimirConfig = yaml "mimir.yaml" (settings.mimir
    // {
      ruler_storage = {
        backend = "local";
        local.directory = mimirRulesDir;
      };
    });

  alloyConfig = pkgs.writeTextFile {
    name = "config.alloy";
    checkPhase = ''${pkgs.grafana-alloy}/bin/alloy validate "$out"'';
    text = alloyText;
  };
  alloyText = ''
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
      scrape_interval = "60s"
    }

    // Success timestamps survive missed scrapes and Loki outages.
    prometheus.exporter.unix "periodic_jobs" {
      set_collectors = ["textfile"]
      textfile {
        directory = "${config.lgtm.jobMetricsDir}"
      }
    }

    prometheus.scrape "periodic_jobs" {
      targets         = prometheus.exporter.unix.periodic_jobs.targets
      forward_to      = [prometheus.remote_write.mimir.receiver]
      scrape_interval = "60s"
    }

    // --- logs: tail periodic launchd jobs' logs, forward to Loki ----------
    loki.write "loki" {
      endpoint {
        url = "http://127.0.0.1:3100/loki/api/v1/push"
        // Bound retries. The optional Alloy WAL also drops exhausted batches
        // and would compete for disk space with Loki's WAL.
        min_backoff_period  = "500ms"
        max_backoff_period  = "1m"
        max_backoff_retries = 20
        remote_timeout      = "10s"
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
      forward_to = [loki.process.job_logs.receiver]
    }

    // Otherwise each line is stamped with the time Alloy reads it, so a job outcome read late, or
    // read again after Alloy loses its place in the file, would pass for a recent one. Outcome
    // lines (from hosts/darwin.nix's runPeriodicJob) carry the time the job finished; use that.
    // A replayed old outcome then lands at its original time (or Loki rejects it as out of
    // order). Outcome lines also get their own stream (kind="job_outcome").
    // Loki rejects a line more than an hour older than the newest in its stream, and the
    // job's other output is stamped when Alloy reads it, so after Alloy catches up, sharing a
    // stream with that output would get recent outcomes rejected.
    loki.process "job_logs" {
      stage.match {
        selector = "{job=\"launchd\"} |= \"periodic_job=\""

        stage.static_labels {
          values = { kind = "job_outcome" }
        }

        stage.logfmt {
          mapping = { "time" = "" }
        }

        stage.timestamp {
          source = "time"
          format = "RFC3339"
        }
      }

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

    [log]
    mode = console

    [security]
    admin_user     = admin
    admin_password = $__file{${grafanaSecrets.adminPasswordFile}}
    secret_key     = $__file{${grafanaSecrets.secretKeyFile}}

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

  # These agents keep their stdout and stderr open across rotations.
  withRotatingLog = pkgs.writeShellScript "with-rotating-log" ''
    exec ${pkgs.python3}/bin/python3 -I ${./agent-log.py} "$@"
  '';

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
    command = "${withRotatingLog} ${name} ${lib.getExe start}";
    serviceConfig = {
      KeepAlive = true;
      RunAtLoad = true;
    };
  };
in {
  options.lgtm.jobMetricsDir = lib.mkOption {
    type = lib.types.str;
    description = "Directory containing the launchd jobs' Prometheus textfiles.";
  };
  options.lgtm.mimirRuleGroups = lib.mkOption {
    type = lib.types.listOf (lib.types.attrsOf lib.types.anything);
    default = [];
    description = ''
      Prometheus rule groups for Mimir's ruler to evaluate independently of Loki.
      No Alertmanager is configured, so alerts show in Grafana's alert list and notify no one.
    '';
  };

  config = {
    lgtm.mimirRuleGroups = [
      {
        name = "logging";
        rules = [
          {
            alert = "AlloyDroppedLogEntries";
            # A drop before the first self-scrape has no baseline for increase().
            # During a process's first 15 minutes every drop it reports is recent.
            expr = ''
              sum(increase(loki_write_dropped_entries_total{job="alloy"}[15m])) > 0
              or sum(
                loki_write_dropped_entries_total{job="alloy"}
                and on(job, instance) ((time() - process_start_time_seconds{job="alloy"} >= 0) < 900)
              ) > 0
            '';
            annotations.summary = "Alloy dropped log entries in the last 15 minutes.";
          }
          {
            alert = "LokiWalDiskFull";
            # The counter increments only when Loki starts blocking writes.
            expr = ''
              sum(increase(loki_ingester_wal_disk_full_failures_total{job="loki"}[15m])) > 0
              or max(loki_ingester_wal_disk_usage_percent{job="loki"}) >= ${toString settings.loki.ingester.wal.disk_full_threshold}
            '';
            annotations.summary = "Loki is at its WAL disk cutoff or blocked writes in the last 15 minutes.";
          }
          {
            alert = "LokiWalLowDiskSpace";
            # Despite the name this gauge is a fraction. Warn before the 99% cutoff.
            expr = ''max(loki_ingester_wal_disk_usage_percent{job="loki"}) >= 0.98'';
            annotations.summary = "Loki's volume is at least 98% full. Free space before WAL writes stop at 99%.";
          }
        ];
      }
    ];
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
        dirs = ["${lokiDir}/chunks" "${lokiDir}/compactor"];
        exec = "${pkgs.grafana-loki}/bin/loki -config.file=${lokiConfig}";
      };

      tempo = agent {
        name = "tempo";
        dirs = ["${tempoDir}/traces" "${tempoDir}/wal" "${tempoDir}/generator/wal"];
        exec = "${pkgs.tempo}/bin/tempo --config.file=${tempoConfig}";
      };

      mimir = agent {
        name = "mimir";
        dirs = map (d: "${mimirDir}/${d}") ["data" "blocks" "tsdb-sync" "tsdb" "data-ruler" "compactor"];
        exec = "${pkgs.mimir}/bin/mimir --config.file=${mimirConfig}";
      };

      alloy = agent {
        name = "alloy";
        # Jobs create their own textfile directory. Alloy must also start without it.
        dirs = [alloyDir];
        exec = "${pkgs.grafana-alloy}/bin/alloy run ${alloyConfig} --server.http.listen-addr=127.0.0.1:12345 --storage.path=${lib.escapeShellArg alloyDir} --disable-reporting";
      };

      grafana = agent {
        name = "grafana";
        dirs = ["${grafanaDir}/data" "${grafanaDir}/logs" "${grafanaDir}/plugins"];
        inherit (grafanaSecrets) setup;
        exec = "${pkgs.grafana}/bin/grafana server -homepath ${pkgs.grafana}/share/grafana -config ${grafanaIni}";
      };
    };
  };
}
