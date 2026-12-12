# A Nix remote builder for aarch64-linux (native) and x86_64-linux (via Rosetta), running in
# Apple's `container` (https://github.com/apple/container), which must be installed separately.
#
# nix-darwin's `nix.linux-builder` can't be used with Determinate Nix (it asserts `nix.enable`), and
# its QEMU VM can't use Rosetta. Determinate's own native Linux builder shares this machine's
# case-insensitive store, which breaks some Linux builds (see below).
#
# The container is disposable, and is recreated on every start. What must survive lives in
# `stateDir` and in a container volume holding the builder's Nix store.
#
# The agent generates SSH keys in `stateDir` on first start. The root-run Nix daemon reads the
# client key and known_hosts from there too.
#
# The builder signs everything it builds with a key which the agent also generates there, and which
# this machine's Nix trusts, so that the builder's outputs can be copied into this machine's store
# (`nix copy --from ssh-ng://rosetta-builder ...`). Paths it substituted keep their cache's signature.
#
# After `darwin-rebuild switch` changes the Nix settings below, restart the Nix daemon:
#   sudo launchctl kickstart -k system/systems.determinate.nix-daemon
{pkgs, ...}: let
  name = "rosetta-builder";
  port = 31122;
  cpus = 8;
  memory = "16G";
  # No spaces: ssh_config's UserKnownHostsFile takes a space-separated list.
  stateDir = "/Users/patrick/.local/state/rosetta-builder";
  # Only the host key and authorized_keys are mounted into the container, not the client key.
  containerDir = "${stateDir}/container";
  clientKey = "${stateDir}/client_ed25519";
  knownHosts = "${stateDir}/known_hosts";
  # The signing key lives with the container's other configuration, so it survives the container
  # being recreated; the agent writes its public half into trustedKeyConf, which nix.custom.conf
  # includes.
  signingKey = "${containerDir}/signing-key";
  trustedKeyConf = "${stateDir}/trusted-public-key.conf";
  # The builder's Nix store. Changing the size recreates the volume, emptying the store.
  storeVolume = "${name}-nix";
  storeGiB = 100;
  storeSize = "${toString storeGiB}G";
  # Whenever the store's free space drops below a tenth of the volume, Nix deletes garbage until a
  # third is free.
  gib = 1024 * 1024 * 1024;
  minFree = storeGiB * gib / 10;
  maxFree = storeGiB * gib / 3;

  containerCli = "/usr/local/bin/container";
  # `nixos/nix:latest` as of 2026-10-22.
  image = "docker.io/nixos/nix@sha256:f159a58f390677f41e8e900a74b6e2f9c7f27b364122ae6acf7a652ce6c551c0";

  linuxPkgs = import pkgs.path {system = "aarch64-linux";};
  # These are realised inside the container (from cache.nixos.org), not on this machine, so we
  # discard the string context to stop nix-darwin from trying to fetch them here.
  linuxPath = drv: builtins.unsafeDiscardStringContext "${drv}";
  utilLinux = linuxPath linuxPkgs.util-linux.bin;
  openssh = linuxPath linuxPkgs.openssh;

  entrypoint = pkgs.writeTextDir "entrypoint.sh" ''
    #!/bin/sh
    set -eu

    PATH=/root/.nix-profile/bin:/nix/var/nix/profiles/default/bin:$PATH

    # The image's nix.conf, passwd and group are symlinks into its Nix store. Replace them with
    # copies, so that writing to them doesn't modify a store path.
    for f in /etc/nix/nix.conf /etc/passwd /etc/group; do
      if [ -L "$f" ]; then cp --remove-destination "$(readlink -f "$f")" "$f"; fi
    done

    cat > /etc/nix/nix.conf <<'CONF'
    build-users-group = nixbld
    trusted-public-keys = cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=
    experimental-features = nix-command flakes ca-derivations
    extra-platforms = x86_64-linux
    sandbox = true
    sandbox-fallback = false
    max-jobs = auto
    trusted-users = root
    secret-key-files = /config/signing-key
    min-free = ${toString minFree}
    max-free = ${toString maxFree}
    CONF

    # The image's store is at /nix until we mount the volume's store over it.
    #
    # Mounting needs util-linux. Copy it from the volume's store, which (only if it doesn't already
    # have it) substitutes it there first, so that later starts need no network.
    nix copy --no-check-sigs --from 'local?root=/nix-volume' ${utilLinux}
    # The image's root filesystem refers into its store (e.g. /bin/sh), so copy the image's store
    # into the volume's (a no-op for paths it already has), and keep exactly those paths alive.
    nix copy --no-check-sigs --all --to 'local?root=/nix-volume'
    rm -rf /nix-volume/nix/var/nix/gcroots/image
    mkdir -p /nix-volume/nix/var/nix/gcroots/image /nix-volume/nix/var/nix/gcroots/entrypoint
    nix path-info --all | xargs ln -s -t /nix-volume/nix/var/nix/gcroots/image
    # Use the image's profiles: PATH finds Nix through the default one, and NIX_PATH finds nixpkgs
    # through root's channels.
    rm -rf /nix-volume/nix/var/nix/profiles
    cp -a /nix/var/nix/profiles /nix-volume/nix/var/nix/profiles
    ${utilLinux}/bin/mount --bind /nix-volume/nix /nix
    # Give space that garbage collection frees back to the volume's image file on the Mac.
    ${utilLinux}/bin/mount -o remount,discard /nix-volume

    nix-store --realise ${openssh} --add-root /nix/var/nix/gcroots/entrypoint/openssh > /dev/null

    # The runtime overmounts parts of /proc and /sys. While those are present, the kernel refuses
    # a fresh procfs mount inside a user namespace, which Nix's sandbox needs.
    cut -d' ' -f5 /proc/self/mountinfo | grep -E '^/(proc/.|sys/firmware)' | sort -r | while read -r m; do
      ${utilLinux}/bin/umount "$m" || ${utilLinux}/bin/umount -l "$m"
    done

    # `container --rosetta` registers Rosetta without the P (preserve-argv0) flag, so the kernel
    # replaces argv[0] with the interpreted binary's path. nixpkgs wrappers rely on argv[0] (e.g. a
    # python3.withPackages env finds its site-packages through it), so re-register with POCF.
    mkdir -p /mnt/rosetta /binfmt_misc
    ${utilLinux}/bin/mount -t virtiofs rosetta /mnt/rosetta
    ${utilLinux}/bin/mount -t binfmt_misc binfmt_misc /binfmt_misc
    if [ -e /binfmt_misc/x86_64 ]; then echo -1 > /binfmt_misc/x86_64; fi
    printf '%s' ':x86_64:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/mnt/rosetta/rosetta:POCF' > /binfmt_misc/register

    mkdir -p /etc/ssh /root/.ssh /var/empty /run
    install -m 600 /config/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key
    install -m 600 /config/authorized_keys /root/.ssh/authorized_keys
    # The image's root account is locked ("!"), which sshd rejects even for key auth; "*" means
    # "no password" without being locked.
    { echo 'root:*:1::::::'; grep -v '^root:' /etc/shadow; } > /etc/shadow.new
    mv /etc/shadow.new /etc/shadow
    grep -q '^sshd:' /etc/passwd || echo 'sshd:x:74:74:sshd:/var/empty:/bin/false' >> /etc/passwd
    grep -q '^sshd:' /etc/group || echo 'sshd:x:74:' >> /etc/group

    cat > /etc/ssh/sshd_config <<CONF
    Port 22
    HostKey /etc/ssh/ssh_host_ed25519_key
    PermitRootLogin prohibit-password
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    AuthorizedKeysFile /root/.ssh/authorized_keys
    SetEnv PATH=$PATH:/bin:/usr/bin
    CONF

    exec ${openssh}/bin/sshd -D -e -f /etc/ssh/sshd_config
  '';

  createArgs = [
    "--name"
    name
    "--arch"
    "arm64"
    "--rosetta"
    # For unmounting the /proc overmounts and registering binfmt_misc.
    "--cap-add"
    "ALL"
    "--cpus"
    (toString cpus)
    "--memory"
    memory
    "--publish"
    "127.0.0.1:${toString port}:22"
    "--volume"
    "${containerDir}:/config"
    "--volume"
    "${storeVolume}:/nix-volume"
    "--volume"
    "${entrypoint}:/entrypoint"
    image
    "sh"
    "/entrypoint/entrypoint.sh"
  ];
  start = pkgs.writeShellScript "${name}-start" ''
    set -eu
    mkdir -p ${pkgs.lib.escapeShellArg containerDir}
    chmod 700 ${pkgs.lib.escapeShellArg stateDir}
    if [ ! -e ${pkgs.lib.escapeShellArg clientKey} ]; then
      ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" -C ${name}-client -f ${pkgs.lib.escapeShellArg clientKey}
    fi
    if [ ! -e ${pkgs.lib.escapeShellArg "${containerDir}/ssh_host_ed25519_key"} ]; then
      ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" -C ${name}-host -f ${pkgs.lib.escapeShellArg "${containerDir}/ssh_host_ed25519_key"}
    fi
    if [ ! -e ${pkgs.lib.escapeShellArg signingKey} ]; then
      ${pkgs.nix}/bin/nix-store --generate-binary-cache-key ${name}-1 ${pkgs.lib.escapeShellArg signingKey} ${pkgs.lib.escapeShellArg "${signingKey}.pub"}
    fi
    echo "extra-trusted-public-keys = $(cat ${pkgs.lib.escapeShellArg "${signingKey}.pub"})" > ${pkgs.lib.escapeShellArg trustedKeyConf}
    cp ${pkgs.lib.escapeShellArg "${clientKey}.pub"} ${pkgs.lib.escapeShellArg "${containerDir}/authorized_keys"}
    echo "${name} $(cut -d' ' -f1,2 ${pkgs.lib.escapeShellArg "${containerDir}/ssh_host_ed25519_key.pub"})" > ${pkgs.lib.escapeShellArg knownHosts}

    ${containerCli} system start --disable-kernel-install

    if ${containerCli} inspect ${name} > /dev/null 2>&1; then
      ${containerCli} delete --force ${name}
    fi
    if info=$(${containerCli} volume inspect ${storeVolume} 2>/dev/null); then
      # Deleting the volume empties the store, so do that only on a size we could read.
      if ! size=$(echo "$info" | ${pkgs.jq}/bin/jq -er '.[0].configuration.options.size | select(type == "string" and . != "")'); then
        echo "Can't read ${storeVolume}'s size from \`container volume inspect\`; not starting" >&2
        exit 1
      fi
      if [ "$size" != ${storeSize} ]; then
        echo "${storeVolume} isn't ${storeSize}; recreating it, which empties the builder's store"
        ${containerCli} volume delete ${storeVolume}
      fi
    fi
    if ! ${containerCli} volume inspect ${storeVolume} > /dev/null 2>&1; then
      ${containerCli} volume create -s ${storeSize} ${storeVolume}
    fi
    ${containerCli} create ${pkgs.lib.escapeShellArgs createArgs}
    exec ${containerCli} start --attach ${name}
  '';
in {
  launchd.user.agents.${name} = {
    command = "${start} > /tmp/${name}.log 2>&1";
    serviceConfig = {
      KeepAlive = true;
      RunAtLoad = true;
    };
  };

  # Nix passes no host key of its own (the `-` in `builders`), so ssh uses this known_hosts.
  environment.etc."ssh/ssh_config.d/200-${name}.conf".text = ''
    Host ${name}
      User root
      Hostname 127.0.0.1
      Port ${toString port}
      HostKeyAlias ${name}
      IdentityFile "${clientKey}"
      UserKnownHostsFile "${knownHosts}"
      StrictHostKeyChecking yes
  '';

  # Determinate's own native Linux builder builds against the host's case-insensitive store, which
  # breaks e.g. ncurses' terminfo (`l/` vs `L/`) and hence the NixOS initrd. Nix would still use it
  # for `preferLocalBuild` derivations, so turn it off. (It sets `external-builders` after including
  # nix.custom.conf, so we can't override it there.)
  environment.etc."determinate/config.json".text = builtins.toJSON {
    builder.state = "disabled";
  };

  # Determinate Nix owns /etc/nix/nix.conf and includes this file.
  environment.etc."nix/nix.custom.conf" = {
    text = ''
      extra-experimental-features = nix-command flakes ca-derivations
      builders = ssh-ng://${name} aarch64-linux,x86_64-linux - ${toString cpus} 1 big-parallel,benchmark - -
      builders-use-substitutes = true
      !include ${trustedKeyConf}
    '';
    # The file as the Determinate installer wrote it.
    knownSha256Hashes = ["2e24c043dd5f54a2181b8100fff9724daea583161825180e15f439a1bd304f56"];
  };
}
