{pkgs}: let
  home = import ../home-manager/home.nix {inherit pkgs;};
  nvim = home.programs.neovim;
  roslyn =
    pkgs.lib.findFirst (p: (p.plugin.pname or "") == "roslyn.nvim")
    (throw "roslyn.nvim missing")
    nvim.plugins;
  config = pkgs.writeText "roslyn.lua" roslyn.config;
in
  pkgs.runCommand "roslyn-test" {
    nativeBuildInputs = [pkgs.neovim-unwrapped] ++ (nvim.extraPackages or []);
  } ''
    export HOME="$TMPDIR"
    export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
    test -z "$(command -v dotnet)"

    # Simulate entering a project flake with its own SDK.
    export PATH="${pkgs.dotnet-sdk_8}/bin:$PATH"
    export DOTNET_ROOT="${pkgs.dotnet-sdk_8}/share/dotnet"
    echo '{"sdk":{"version":"${pkgs.dotnet-sdk_8.version}"}}' > global.json
    cat > Example.csproj <<'EOF'
    <Project Sdk="Microsoft.NET.Sdk">
      <PropertyGroup>
        <TargetFramework>net8.0</TargetFramework>
        <DefineConstants>PROJECT_LOADED</DefineConstants>
      </PropertyGroup>
    </Project>
    EOF
    cat > Library.cs <<'EOF'
    #if PROJECT_LOADED
    class Library { int Number => "wrong"; }
    #endif
    EOF
    mkdir empty
    dotnet restore --source "$PWD/empty"
    nvim --headless -u NONE -i NONE -l ${./roslyn.lua} ${roslyn.plugin} ${config}
    mkdir "$out"
  ''
