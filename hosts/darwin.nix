{pkgs, ...}: let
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
  mbsync = import ../pkgs/mbsync.nix {inherit pkgs;};

  # Inside ~/Library/Logs (mode 700); launchd creates the directory if missing.
  # darwin-modules/observability.nix ships these logs to Loki.
  jobLogDir = "/Users/patrick/Library/Logs/periodic-jobs";
  periodicJob = name: {
    interval,
    command,
  }: {
    inherit command;
    serviceConfig = {
      KeepAlive = false;
      RunAtLoad = true;
      StartInterval = interval;
      StandardOutPath = "${jobLogDir}/${name}.out.log";
      StandardErrorPath = "${jobLogDir}/${name}.err.log";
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
  launchd.user.agents = builtins.mapAttrs periodicJob {
    mbsync-btinternet = {
      interval = 60;
      command = "${mbsync}/bin/mbsync BTInternet";
    };

    mbsync-proton = {
      interval = 60;
      command = "${mbsync}/bin/mbsync Proton";
    };

    mbsync-gmail = {
      # Refresh token is 60min long, so do this more often than that!
      interval = 30;
      command = "${mbsync}/bin/mbsync Gmail";
    };

    backup-calendar = {
      interval = 3600;
      command = ''${pkgs.bash}/bin/bash -c "mkdir -p '/Users/patrick/Library/Application Support/RadicaleBackups' && if [ ! -d '/Users/patrick/Library/Application Support/RadicaleBackups/.git' ] ; then ${boundedGit} clone root@patrickstevens.co.uk:/preserve/radicale/data/.git '/Users/patrick/Library/Application Support/RadicaleBackups'; fi && ${boundedGit} --git-dir '/Users/patrick/Library/Application Support/RadicaleBackups/.git' --work-tree '/Users/patrick/Library/Application Support/RadicaleBackups/' pull"'';
    };

    sync-nixpkgs = {
      interval = 36000;
      command = ''${pkgs.bash}/bin/bash -c "if [ -d /Users/patrick/Documents/GitHub/nixpkgs ] ; then ${boundedGit} --git-dir /Users/patrick/Documents/GitHub/nixpkgs/.git --work-tree '/Users/patrick/Documents/GitHub/nixpkgs/' fetch origin ; fi"'';
    };

    sync-dotnet-api-docs = {
      interval = 36000;
      command = ''${pkgs.bash}/bin/bash -c "if [ -d /Users/patrick/Documents/GitHub/dotnet-api-docs ] ; then ${boundedGit} --git-dir /Users/patrick/Documents/GitHub/dotnet-api-docs/.git --work-tree '/Users/patrick/Documents/GitHub/dotnet-api-docs' fetch origin ; fi"'';
    };

    sync-dotnet-docs = {
      interval = 36000;
      command = ''${pkgs.bash}/bin/bash -c "if [ -d /Users/patrick/Documents/GitHub/dotnet-docs ] ; then ${boundedGit} --git-dir /Users/patrick/Documents/GitHub/dotnet-docs/.git --work-tree '/Users/patrick/Documents/GitHub/dotnet-docs' fetch origin ; fi"'';
    };
  };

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

  # because of Determinate
  nix.enable = false;

  # Auto upgrade nix package and the daemon service.
  # nix.package = pkgs.nixVersions.stable;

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

  # Sandbox causes failure: https://github.com/NixOS/nix/issues/4119
  # ignored because of Determinate
  # nix.settings.sandbox = false;

  # Optimising store leads to transient build failures https://github.com/NixOS/nix/issues/7273
  # and syspolicyd lockups https://github.com/nix-darwin/nix-darwin/issues/1307 .
  # Don't run `nix store optimise` periodically either: it hardlinks every store file into
  # /nix/store/.links (over a million entries). The kernel can then report a running Nix binary's
  # path as /nix/store/.links/<hash>, and socketfilterfw scans the executable's directory on every
  # new network flow, so one chatty daemon (syncthing) pinned it at a full core.
  nix.extraOptions = ''
    auto-optimise-store = false
    experimental-features = nix-command flakes
    extra-experimental-features = ca-derivations
    max-jobs = auto  # Allow building multiple derivations in parallel
    keep-outputs = true  # Do not garbage-collect build time-only dependencies (e.g. clang)
    keep-derivations = true
    # Allow fetching build results from the Lean Cachix cache
    trusted-substituters = https://lean4.cachix.org/
    trusted-public-keys = cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY= lean4.cachix.org-1:mawtxSxcaiWE24xCXXgh3qnvlTkyU7evRRnGeAhD4Wk=
  '';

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
