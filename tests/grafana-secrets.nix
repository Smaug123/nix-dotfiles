{pkgs}: let
  dir = "Application Support/Grafana/secrets";
  setup = overrides: let
    secrets = pkgs.callPackage ../shared-modules/grafana-secrets.nix ({inherit dir;} // overrides);
  in
    pkgs.writeShellScript "grafana-setup" ''
      set -e
      ${secrets.setup}
    '';
  initialise = setup {};
  interrupted = setup {
    openssl = pkgs.writeShellScriptBin "openssl" ''
      printf ab
      exit 1
    '';
  };
  # Let another startup finish between checking for a secret and publishing it.
  racing = setup {
    openssl = pkgs.writeShellScriptBin "openssl" ''
      set -e
      ${initialise}
      sha256sum '${dir}'/* > winner
      exec ${pkgs.openssl}/bin/openssl "$@"
    '';
  };
in
  pkgs.runCommand "grafana-secrets-test" {} ''
    dir='${dir}'
    expect_failure() {
      if ${interrupted}; then
        echo "Grafana setup ignored the failed generator" >&2
        exit 1
      fi
      test ! -e "$dir/$1"
      test -z "$(find "$dir" -name '.new.*')"
    }

    expect_failure admin-password
    printf '%064d' 1 > "$dir/admin-password"
    sha256sum "$dir/admin-password" > existing
    expect_failure secret-key
    ${initialise}
    sha256sum -c existing

    mkdir race
    cd race
    ${racing}
    sha256sum -c winner
    test "$(stat -c %a "$dir")" = 700
    for file in "$dir/admin-password" "$dir/secret-key"; do
      test "$(stat -c '%a %s' "$file")" = '400 64'
      grep -Eq '^[0-9a-f]{64}$' "$file"
    done
    ${initialise}
    sha256sum -c winner
    mkdir "$out"
  ''
