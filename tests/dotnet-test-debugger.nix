{pkgs}: let
  dotnet = pkgs.writeShellScriptBin "dotnet" ''
    set -e
    if [[ "$1" == build ]]; then
      test "$VSTEST_HOST_DEBUG" = 0
      exit
    fi

    printf '%s\n' "$VSTEST_HOST_DEBUG" "$DOTNET_ROOT" "$@" > invocation
    # Exercise both streams. VSTest waits for the debugger before exiting.
    if [[ $# == 3 ]]; then exec >&2; fi
    printf 'Process Id: 12'
    ${pkgs.coreutils}/bin/sleep 0.05
    echo '345, Name: testhost'
    for i in {1..100}; do
      if [[ -e attached ]]; then
        : > done
        exit
      fi
      ${pkgs.coreutils}/bin/sleep 0.02
    done
    exit 1
  '';
in
  pkgs.runCommand "dotnet-test-debugger-test" {
    nativeBuildInputs = [pkgs.neovim-unwrapped dotnet];
  } ''
    export HOME=$TMPDIR
    nvim --headless -u NONE -i NONE -l ${./dotnet-test-debugger.lua} \
      ${../home-manager/nvim/build-utils.lua} ${../home-manager/nvim/dotnet.lua}
    mkdir "$out"
  ''
