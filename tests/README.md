## Whisper on Apple Silicon

Run the smoke test on macOS with `nix flake check` or on its own with

```sh
nix build --no-link --print-build-logs .#checks.aarch64-darwin.whisper
```

The check generates one second of silence, runs `normalize.sh`, verifies the
16 kHz sample rate, then runs `whisper-cpp` on the CPU. It checks that the JSON
result names the pinned large-v3 model and contains a transcription array.
The first build needs the same 3.1 GB model as the Darwin home configuration.

## Darwin logging outages

Run `nix build --no-link --print-build-logs .#checks.aarch64-darwin.logging-outages`.
The check runs the launchd wrapper in a temporary home, limits file writes to
one byte to simulate a storage failure, tests the Mimir rules with promtool
and rotates a continuous stream of agent output. It leaves running services alone.

During a Loki outage, read the last successful Unix timestamp for each job
in `~/Library/Application Support/periodic-jobs/*.prom`. Alloy scrapes those
files once a minute. Mimir evaluates the alerts shown in Grafana. The original
job logs remain in `~/Library/Logs/periodic-jobs`. A log batch can still be
dropped after 20 attempts, even with Alloy's experimental WAL enabled.

For Alloy, Grafana, Loki, Mimir and Tempo, look under
`~/Library/Logs/lgtm/<service>/current` using the lowercase service name.
Each directory keeps the current log and four archives of about 1 MiB each.
If a write or rotation fails, the wrapper discards that chunk and tries
the next one so the service can keep running. It reports the first failure
to the macOS system log on a best-effort basis. Search Console for
`lgtm: dropping log output`. The wrapper forwards SIGTERM and gives
the log reader up to two seconds to drain after the service exits.

## Grafana secrets

Run the shared startup check on Darwin or Linux with `nix flake check`.
It uses a temporary directory, interrupts generation of each secret, and
simulates a second startup winning the race to create the files. It checks
permissions and verifies that retries preserve the completed secrets.
The check runs without a VM or access to the host's Grafana data.

## Waybar on Linux

Run the check for Capybara with `nix build --no-link .#checks.x86_64-linux.waybar`
or for Earthworm with `nix build --no-link .#checks.aarch64-linux.waybar`.

The check loads the host's Waybar configuration and style under headless Sway.
It starts playerctld and two mock players on a private D-Bus session, then reads
the visible labels through the accessibility API. It checks missing titles and
artists, markup escaping, playback state and switching between players.
It needs no physical input devices or running desktop session.

## Capybara VM

Run capybara's VM check on an x86_64 Linux machine with KVM:

```sh
nix build --print-build-logs .#checks.x86_64-linux.capybara-vm
```

It also runs as part of `nix flake check`, including in GitHub Actions. The VM uses
6 GiB of RAM and builds the full desktop and Home Manager configuration, so allow
space for its Nix store closure as well as its temporary disk.

The test imports the same modules as the deployed host, replacing
`hardware/capybara.nix` with the test driver's virtual disks and networking. It
checks boot, user groups and shell, Home Manager activation, observability service
health, Grafana's provisioned datasources and persistent generated secrets,
metrics flowing through Alloy into Mimir, and journal entries reaching Loki.
It needs no personal credentials or internet access inside the VM.

This does not exercise the physical disks, bootloader, GPU or interactive desktop.
Earthworm's Asahi hardware and the macOS configuration retain their evaluation
checks; the VM check is exposed only for `x86_64-linux`.

For interactive debugging, build and start the driver:

```sh
nix build .#checks.x86_64-linux.capybara-vm.driverInteractive
./result/bin/nixos-test-driver
```
