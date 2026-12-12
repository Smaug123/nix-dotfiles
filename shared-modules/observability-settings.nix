# Loki, Tempo and Mimir configuration for a single-machine LGTM stack listening on 127.0.0.1,
# shared by every host that runs one. A plain function, not a module: each host decides how to
# run the services (systemd on NixOS, launchd agents on Darwin) and passes in what differs.
{
  # State directories. Absolute, because a relative path would resolve against the service
  # manager's working directory, which differs by platform (launchd's is a read-only /).
  lokiDir,
  tempoDir,
  mimirDir,
  # Where Tempo receives OTLP traces, as host:port, for gRPC and HTTP.
  tempoOtlp,
  # The fraction of the disk Loki's ingester WAL may fill before it stops writing.
  lokiWalDiskFullThreshold,
}: let
  isAbsolute = path: builtins.substring 0 1 path == "/";
  # How long Loki keeps logs and Mimir keeps metrics; both otherwise keep everything forever.
  # (Tempo's compactor already deletes traces after 14 days by default.)
  retentionDays = 30;
  retentionPeriod = "${toString (retentionDays * 24)}h";
in
  assert builtins.all isAbsolute [lokiDir tempoDir mimirDir];
  assert builtins.attrNames tempoOtlp == ["grpc" "http"];
  assert lokiWalDiskFullThreshold > 0 && lokiWalDiskFullThreshold <= 1; {
    loki = {
      auth_enabled = false;
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = 3100;
        grpc_listen_address = "127.0.0.1";
        grpc_listen_port = 9096;
      };
      # Otherwise the querier sends results back to the frontend on an auto-detected LAN
      # address, but gRPC only listens on 127.0.0.1, so every query hangs.
      frontend.address = "127.0.0.1";
      common = {
        path_prefix = lokiDir;
        replication_factor = 1;
        # Otherwise the address is auto-detected from eth0/en0/lo, none of which is reliably
        # usable: on capybara, lo can briefly lack an address at boot while NetworkManager takes
        # it over. The ring setting alone isn't enough: memberlist-kv still auto-detects unless
        # this is set.
        instance_addr = "127.0.0.1";
        ring = {
          kvstore.store = "inmemory";
          instance_addr = "127.0.0.1";
        };
        storage.filesystem = {
          chunks_directory = "${lokiDir}/chunks";
          rules_directory = "${lokiDir}/rules";
        };
      };
      ingester.wal.disk_full_threshold = lokiWalDiskFullThreshold;
      compactor = {
        working_directory = "${lokiDir}/compactor";
        retention_enabled = true;
        # Required once retention is enabled.
        delete_request_store = "filesystem";
      };
      limits_config.retention_period = retentionPeriod;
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

    tempo = {
      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = 3200;
        grpc_listen_address = "127.0.0.1";
        grpc_listen_port = 9097;
      };
      distributor.receivers.otlp.protocols = {
        grpc.endpoint = tempoOtlp.grpc;
        http.endpoint = tempoOtlp.http;
      };
      storage.trace = {
        backend = "local";
        local.path = "${tempoDir}/traces";
        wal.path = "${tempoDir}/wal";
      };
      # Tempo 3 defaults these to /var/tempo, which neither the sandboxed systemd unit nor a
      # launchd user agent can write to; the live-store fails to start without them, taking
      # ingest with it.
      live_store = {
        wal.path = "${tempoDir}/live-store/traces";
        shutdown_marker_dir = "${tempoDir}/live-store/shutdown-marker";
      };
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

    mimir = {
      target = "all";
      multitenancy_enabled = false;
      # Defaults to ./metrics-activity.log, relative to the working directory.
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
      limits.compactor_blocks_retention_period = retentionPeriod;
      # The querier sends results back to the address the frontend advertises,
      # which defaults to a private-interface IP; gRPC listens on loopback only.
      frontend.address = "127.0.0.1";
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
      ruler = {
        # Defaults to ./data-ruler/, relative to the working directory.
        rule_path = "${mimirDir}/data-ruler";
        ring = {
          instance_addr = "127.0.0.1";
          kvstore.store = "inmemory";
        };
      };
      # Mimir 3 also starts rings for these; unpinned, they take an address auto-detected
      # from eth0/en0, and the querier ring defaults to memberlist.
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
  }
