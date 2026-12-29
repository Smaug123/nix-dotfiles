{host}: let
  inherit (host) pkgs;
  inherit (host.config.launchd.user) agents;
  runner = builtins.head (pkgs.lib.splitString " " agents.mbsync-gmail.command);
  alloyCommand = pkgs.lib.splitString " " agents.alloy.command;
  logger = builtins.head alloyCommand;
  alloyStart = builtins.elemAt alloyCommand 2;
  yaml = (pkgs.formats.yaml {}).generate;
  groups = host.config.lgtm.mimirRuleGroups;
  rules = yaml "rules.yaml" {inherit groups;};
  jobs = (pkgs.lib.findFirst (g: g.name == "periodic-jobs") (throw "missing job rules") groups).rules;
  logging = (pkgs.lib.findFirst (g: g.name == "logging") (throw "missing logging rules") groups).rules;
  firing = name: time: alerts name time [(pkgs.lib.findFirst (r: r.alert == name) (throw "missing ${name}") logging)];
  minutely = builtins.filter (j: pkgs.lib.hasPrefix "mbsync-" j.labels.periodic_job) jobs;
  alerts = name: time: expected: {
    alertname = name;
    eval_time = time;
    exp_alerts =
      map (rule: {
        exp_labels = rule.labels or {};
        exp_annotations = rule.annotations;
      })
      expected;
  };
  testRules = yaml "test.yaml" {
    rule_files = [rules];
    evaluation_interval = "1m";
    tests = [
      {
        interval = "1m";
        input_series = [
          {
            series = ''loki_write_dropped_entries_total{job="alloy",reason="ingester_error"}'';
            values = "100 100 101";
          }
          {
            series = ''loki_ingester_wal_disk_full_failures_total{job="loki"}'';
            values = "1 1 2";
          }
          {
            series = ''loki_ingester_wal_disk_usage_percent{job="loki"}'';
            values = "0.95 0.95 0.985";
          }
        ];
        alert_rule_test =
          pkgs.lib.concatMap (rule: [
            (alerts rule.alert "1m" [])
            (alerts rule.alert "2m" [rule])
          ])
          logging;
      }
      {
        # Both failures happened before the first scrape. The counters stay
        # flat, while Loki remains above its cutoff for more than 15 minutes.
        interval = "1m";
        input_series = [
          {
            series = ''process_start_time_seconds{job="alloy",instance="local"}'';
            values = "0+0x17";
          }
          {
            series = ''loki_write_dropped_entries_total{job="alloy",instance="local",reason="ingester_error"}'';
            values = "1+0x17";
          }
          {
            series = ''loki_ingester_wal_disk_full_failures_total{job="loki"}'';
            values = "1+0x17";
          }
          {
            series = ''loki_ingester_wal_disk_usage_percent{job="loki"}'';
            values = "0.995+0x15 0.99 0.985";
          }
        ];
        alert_rule_test = [
          (firing "AlloyDroppedLogEntries" "1m")
          (alerts "AlloyDroppedLogEntries" "16m" [])
          (firing "LokiWalDiskFull" "1m")
          (firing "LokiWalDiskFull" "16m")
          (alerts "LokiWalDiskFull" "17m" [])
          (firing "LokiWalLowDiskSpace" "17m")
        ];
      }
      {
        # The cutoff may have cleared before Loki's very first scrape.
        interval = "1m";
        input_series = [
          {
            series = ''process_start_time_seconds{job="loki",instance="local"}'';
            values = "0+0x16";
          }
          {
            series = ''loki_ingester_wal_disk_full_failures_total{job="loki",instance="local"}'';
            values = "1+0x16";
          }
          {
            series = ''loki_ingester_wal_disk_usage_percent{job="loki",instance="local"}'';
            values = "0.985+0x16";
          }
        ];
        alert_rule_test = [
          (firing "LokiWalDiskFull" "5m")
          (alerts "LokiWalDiskFull" "16m" [])
        ];
      }
      {
        interval = "1m";
        input_series =
          map (job: {
            series = ''periodic_job_last_success_timestamp_seconds{periodic_job="${job.labels.periodic_job}"}'';
            # Scraping the same old timestamp must not keep the job healthy.
            values = "0+0x20";
          })
          jobs;
        alert_rule_test = [
          (alerts "PeriodicJobNotSucceeding" "14m" [])
          (alerts "PeriodicJobNotSucceeding" "16m" minutely)
          # Ten minutes without scrapes shouldn't erase the less frequent jobs' history.
          (alerts "PeriodicJobNotSucceeding" "30m" minutely)
        ];
      }
      {
        interval = "1m";
        input_series =
          map (job: {
            series = ''periodic_job_last_success_timestamp_seconds{periodic_job="${job.labels.periodic_job}"}'';
            # A clock correction left a future timestamp. A new success supersedes it.
            values = "86400+0x60 3660";
          })
          jobs;
        alert_rule_test = [
          (alerts "PeriodicJobNotSucceeding" "60m" jobs)
          (alerts "PeriodicJobNotSucceeding" "61m" [])
        ];
      }
      {
        alert_rule_test = [
          (alerts "PeriodicJobNotSucceeding" "1m" jobs)
        ];
      }
    ];
  };
in
  assert pkgs.lib.all (name: pkgs.lib.hasPrefix "${logger} ${name} " agents.${name}.command)
  ["alloy" "grafana" "loki" "mimir" "tempo"];
    pkgs.runCommand "logging-outages" {} ''
      export HOME="$TMPDIR/home"
      mkdir -p "$HOME"
      ${pkgs.python3}/bin/python3 -I ${./periodic-jobs.py} ${runner}
      ${pkgs.prometheus.cli}/bin/promtool test rules ${testRules}
      # Block the textfile directory and exercise Alloy's startup script in
      # the disposable home, replacing the final server invocation with true.
      mkdir -p "$HOME/Library/Application Support"
      touch "$HOME/Library/Application Support/periodic-jobs"
      substitute ${alloyStart} alloy-start \
        --replace-fail "${host.config.users.users.patrick.home}/" "$HOME/" \
        --replace-fail "${pkgs.grafana-alloy}/bin/alloy run" "${pkgs.coreutils}/bin/true"
      bash alloy-start
      ${pkgs.python3}/bin/python3 -I ${./agent-logs.py} ${logger} ${../darwin-modules/agent-log.py}
      mkdir "$out"
    ''
