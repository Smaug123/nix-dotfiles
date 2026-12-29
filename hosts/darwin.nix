{
  config,
  pkgs,
  ...
}: let
  boundedGit = pkgs.writeShellScript "bounded-git" ''
    export GIT_TERMINAL_PROMPT=0
    export GIT_SSH_COMMAND="${pkgs.openssh}/bin/ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=2"

    exec ${pkgs.coreutils}/bin/timeout --kill-after=10s 300s \
      ${pkgs.git}/bin/git \
      --no-optional-locks \
      -c http.lowSpeedLimit=1000 \
      -c http.lowSpeedTime=30 \
      "$@"
  '';
  # The same mbsync, with the same SASL plugins, that home-manager/modules/mail.nix configures.
  mbsync = config.home-manager.users.patrick.programs.mbsync.package;

  # Inside ~/Library/Logs (mode 700); launchd creates the directory if missing.
  # darwin-modules/observability.nix ships these logs to Loki.
  jobLogDir = "/Users/patrick/Library/Logs/periodic-jobs";
  jobMetricsDir = "Library/Application Support/periodic-jobs";

  # Runs a periodic job's command, then appends its outcome to the job's stdout log in logfmt.
  # Exits with the command's status, so `launchctl list` still shows it.
  # `time` is when the command finished. darwin-modules/observability.nix makes it the line's
  # timestamp in Loki, so a line read late, or read again, can't pass for a recent outcome.
  runPeriodicJob = pkgs.writeShellScript "run-periodic-job" ''
    name=$1
    shift
    status=0
    "$@" || status=$?
    read -r epoch finished < <(${pkgs.coreutils}/bin/date -u '+%s %Y-%m-%dT%H:%M:%SZ')
    # The textfile collector only sees complete *.prom files. Keep the previous
    # success across failures, even if the log sink or the disk is unavailable.
    if [ "$status" = 0 ] && [ -n "$epoch" ]; then
      (
        umask 077
        dir="$HOME/${jobMetricsDir}"
        ${pkgs.coreutils}/bin/mkdir -p "$dir" || exit 1
        tmp=$(${pkgs.coreutils}/bin/mktemp "$dir/.$name.XXXXXXXX") || exit 1
        trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
        ${pkgs.coreutils}/bin/printf 'periodic_job_last_success_timestamp_seconds{periodic_job="%s"} %s\n' "$name" "$epoch" > "$tmp" &&
          ${pkgs.coreutils}/bin/mv -fT "$tmp" "$dir/$name.prom"
      ) || echo "Could not record last success of $name" >&2
    fi
    echo "periodic_job=$name exit_status=$status time=$finished"
    exit "$status"
  '';

  periodicJob = name: {
    interval,
    command,
  }:
    assert builtins.match "[a-z0-9-]+" name != null; {
      # launchd runs this with `/bin/sh -c`, which splits `command` into the wrapper's arguments
      # exactly as it would have split `command` on its own.
      command = "${runPeriodicJob} ${name} ${command}";
      serviceConfig = {
        KeepAlive = false;
        RunAtLoad = true;
        StartInterval = interval;
        StandardOutPath = "${jobLogDir}/${name}.out.log";
        StandardErrorPath = "${jobLogDir}/${name}.err.log";
      };
    };

  # One alert per job, firing while the job has had no successful run for three of its intervals,
  # and at least 15 minutes, so that a single transient failure of a minutely job doesn't fire it.
  # That covers a job that keeps failing and one that has stopped running. Expect these to fire
  # briefly after the Mac wakes, until each job's first run.
  periodicJobRules = jobs: {
    name = "periodic-jobs";
    rules =
      pkgs.lib.mapAttrsToList (name: {interval, ...}: let
        window = toString (pkgs.lib.max 900 (3 * interval));
        samples = ''periodic_job_last_success_timestamp_seconds{periodic_job="${name}"}[${window}s]'';
      in {
        alert = "PeriodicJobNotSucceeding";
        # Compare the completion time, not the scrape time. Look back over the
        # full window so a gap in scrapes doesn't erase a known success.
        expr = "time() - max(max_over_time(${samples})) >= ${window} or absent_over_time(${samples})";
        labels.periodic_job = name;
        annotations.summary = "No recorded success for ${name} in the last ${window}s. Check ${jobLogDir}/${name}.*.log";
      })
      jobs;
  };

  periodicJobs = {
    mbsync-btinternet = {
      interval = 60;
      command = "${mbsync}/bin/mbsync BTInternet";
    };

    mbsync-proton = {
      interval = 60;
      command = "${mbsync}/bin/mbsync Proton";
    };

    mbsync-gmail = {
      # The PassCmd fetches a fresh access token whenever the stored one has expired, so the
      # interval only decides how current the mail is.
      interval = 60;
      command = "${mbsync}/bin/mbsync Gmail";
    };

    backup-calendar = {
      interval = 3600;
      command = ''${pkgs.bash}/bin/bash -c "mkdir -p '/Users/patrick/Library/Application Support/RadicaleBackups' && if [ ! -d '/Users/patrick/Library/Application Support/RadicaleBackups/.git' ] ; then ${boundedGit} clone root@patrickstevens.co.uk:/preserve/radicale/data/.git '/Users/patrick/Library/Application Support/RadicaleBackups'; fi && ${boundedGit} --git-dir '/Users/patrick/Library/Application Support/RadicaleBackups/.git' --work-tree '/Users/patrick/Library/Application Support/RadicaleBackups/' pull"'';
    };

    # Fails, and so alerts, if the checkout is missing or unreadable (e.g. macOS denies access to
    # ~/Documents), rather than skipping the fetch and reporting success.
    sync-nixpkgs = {
      interval = 36000;
      command = "${boundedGit} -C /Users/patrick/Documents/GitHub/nixpkgs fetch origin";
    };

    sync-dotnet-api-docs = {
      interval = 36000;
      command = "${boundedGit} -C /Users/patrick/Documents/GitHub/dotnet-api-docs fetch origin";
    };
  };
in {
  imports = [
    ../darwin-modules/observability.nix
    ../darwin-modules/rosetta-builder.nix
  ];

  # List packages installed in system profile. To search by name, run:
  # $ nix-env -qaP | grep wget

  environment.systemPackages = [
    pkgs.coreutils
    pkgs.git
    pkgs.python3
  ];

  users.users.patrick = {
    home = "/Users/patrick";
    name = "patrick";
  };

  # This line is required; otherwise, on shell startup, you won't have Nix stuff in the PATH.
  programs.zsh.enable = true;
  programs.zsh.enableGlobalCompInit = false;
  programs.zsh.enableBashCompletion = false;
  programs.zsh.promptInit = "";
  programs.gnupg.agent.enable = true;

  # User agents (~/Library/LaunchAgents, run in the primary user's GUI domain), not
  # `launchd.agents`: those go in /Library/LaunchAgents and run as whoever logs in, ignoring
  # `UserName` (launchd.plist(5): it only applies to the system domain).
  launchd.user.agents = builtins.mapAttrs periodicJob periodicJobs;
  lgtm.jobMetricsDir = "${config.users.users.patrick.home}/${jobMetricsDir}";
  lgtm.mimirRuleGroups = [(periodicJobRules periodicJobs)];

  # launchd appends to the jobs' logs and reopens them on every run, so newsyslog can rotate
  # them without signalling anyone (`N`; by default it would HUP syslogd).
  system.newsyslog = {
    enable = true;
    files.periodic-jobs = [
      {
        logfilename = "${jobLogDir}/*.log";
        owner = "patrick";
        group = "staff";
        mode = "600";
        count = 5;
        size = "1024";
        flags = ["G" "N" "Z"];
      }
    ];
    # One line per deleted store path, so this can get big.
    files.nix-gc = [
      {
        logfilename = "/var/log/nix-gc.log";
        mode = "644";
        count = 5;
        size = "1024";
        flags = ["N" "Z"];
      }
    ];
  };

  # Determinate manages Nix, so nix-darwin's `nix.*` options (other than this) do nothing. Nix's
  # configuration goes in /etc/nix/nix.custom.conf, which Determinate's nix.conf includes; see
  # darwin-modules/observability.nix and darwin-modules/rosetta-builder.nix.
  nix.enable = false;

  # nix-darwin's `nix.gc` refuses to run without `nix.enable`, so this is that module by hand.
  # It runs as root because the system profile's generations are root's; without
  # `--delete-older-than`, every old generation stays a GC root forever. This uses Determinate's
  # own Nix, matching the daemon. launchd runs a job missed during sleep on wake.
  launchd.daemons.nix-gc.serviceConfig = {
    ProgramArguments = ["/nix/var/nix/profiles/default/bin/nix-collect-garbage" "--delete-older-than" "30d"];
    StartCalendarInterval = [
      {
        Hour = 3;
        Minute = 15;
      }
    ];
    StandardOutPath = "/var/log/nix-gc.log";
    StandardErrorPath = "/var/log/nix-gc.log";
  };

  # Keep store optimisation off (Nix's default, which Determinate leaves alone): it leads to
  # transient build failures https://github.com/NixOS/nix/issues/7273 and syspolicyd lockups
  # https://github.com/nix-darwin/nix-darwin/issues/1307 .
  # Don't run `nix store optimise` periodically either: it hardlinks every store file into
  # /nix/store/.links (over a million entries). The kernel can then report a running Nix binary's
  # path as /nix/store/.links/<hash>, and socketfilterfw scans the executable's directory on every
  # new network flow, so one chatty daemon (syncthing) pinned it at a full core.

  # Used for backwards compatibility, please read the changelog before changing.
  # $ darwin-rebuild changelog
  system.stateVersion = 4;

  system.primaryUser = "patrick";

  nixpkgs.hostPlatform = "aarch64-darwin";
  nixpkgs.config.allowUnfree = true;
  nixpkgs.overlays = [
    (_f: p: {
      # On aarch64-darwin the `ffmpeg-headless` binary has a broken ad-hoc
      # code signature, so the kernel SIGKILLs it on exec. yt-dlp wraps it
      # and probes ffmpeg by running it; the kill makes yt-dlp report
      # "ffmpeg is not installed" and refuse to merge formats. Wrap the
      # full (validly signed) ffmpeg instead.
      yt-dlp = p.yt-dlp.override {ffmpeg-headless = p.ffmpeg;};
    })
  ];

  home-manager.users.patrick.programs.git.settings.user.signingkey = "6D71064924BE1245";
}
