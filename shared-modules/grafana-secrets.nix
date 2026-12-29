{
  dir,
  lib,
  coreutils,
  openssl,
  writeShellApplication,
}: let
  adminPasswordFile = "${dir}/admin-password";
  secretKeyFile = "${dir}/secret-key";

  # Publish a complete, read-only file in one step. Never replace an existing secret.
  createSecret = writeShellApplication {
    name = "create-secret";
    runtimeInputs = [coreutils openssl];
    text = ''
      target=$1
      if [ -f "$target" ]; then
        chmod 400 "$target"
        exit 0
      fi
      umask 077
      tmp=$(mktemp "$(dirname -- "$target")/.new.XXXXXX")
      trap 'rm -f -- "$tmp"' EXIT
      openssl rand -hex 32 | tr -d '\n' > "$tmp"
      chmod 400 "$tmp"
      # A concurrent creator may already have published its file.
      ln -T -- "$tmp" "$target" || [ -f "$target" ]
    '';
  };
in {
  inherit dir adminPasswordFile secretKeyFile;

  # Both service managers run setup as the user that will run Grafana.
  setup = ''
    ${coreutils}/bin/install -d -m 0700 -- ${lib.escapeShellArg dir}
    ${lib.getExe createSecret} ${lib.escapeShellArg adminPasswordFile}
    ${lib.getExe createSecret} ${lib.escapeShellArg secretKeyFile}
  '';
}
