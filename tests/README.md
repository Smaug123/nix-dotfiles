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
