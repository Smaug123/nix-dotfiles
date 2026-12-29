{pkgs}: let
  home = import ../home-manager/home.nix {inherit pkgs;};
  nvim = home.programs.neovim;
  roslyn =
    pkgs.lib.findFirst (p: (p.plugin.pname or "") == "roslyn.nvim")
    (throw "roslyn.nvim missing")
    nvim.plugins;
  config = pkgs.writeText "roslyn.lua" roslyn.config;
  dotnet = import ../home-manager/dotnet-core-packages.nix {inherit pkgs;};
  checkProject = sdk: let
    framework = "net${pkgs.lib.versions.major sdk.version}.0";
  in ''
    (
      mkdir ${framework}
      cd ${framework}
      export PATH="${sdk}/bin:$PATH"
      export DOTNET_ROOT="${sdk}/share/dotnet"
      echo '{"sdk":{"version":"${sdk.version}"}}' > global.json
      cat > Example.csproj <<'EOF'
    <Project Sdk="Microsoft.NET.Sdk">
      <PropertyGroup>
        <TargetFramework>${framework}</TargetFramework>
        <DefineConstants Condition="'$(NETCoreSdkVersion)' == '${sdk.version}'">PROJECT_LOADED</DefineConstants>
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
    )
  '';
in
  pkgs.runCommand "roslyn-test" {
    nativeBuildInputs = [pkgs.neovim-unwrapped] ++ (nvim.extraPackages or []);
  } ''
    export HOME="$TMPDIR"
    export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
    test -z "$(command -v dotnet)"

    # Separate editor processes share a home, but each flake supplies its own SDK.
    ${checkProject dotnet.sdk_8_0}
    ${checkProject dotnet.sdk_10_0}
    mkdir "$out"
  ''
