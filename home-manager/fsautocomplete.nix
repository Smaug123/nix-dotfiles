{pkgs}: let
  # The pinned nixpkgs bootstrap build lacks dotnet-sdk-10.0.115-linux-arm64.
  sdk =
    if pkgs.stdenv.hostPlatform.system == "aarch64-linux"
    then pkgs.dotnetCorePackages.sdk_10_0-bin
    else pkgs.dotnet-sdk_10;
  arch =
    if pkgs.stdenv.hostPlatform.isAarch64
    then "ARM64"
    else "X64";
  package = pkgs.buildDotnetGlobalTool {
    pname = "fsautocomplete";
    version = "0.88.3";
    nugetHash = "sha256-GyVRrRzu0ADfenI0KAdnvGBgY5CP/t3VAgXw1gZsvGA=";
    dotnet-sdk = sdk;
    dotnet-runtime = sdk;
    # The app host prefers DOTNET_ROOT_<ARCH> over DOTNET_ROOT. Keep the latter
    # pointing at the dev shell's SDK for Ionide's project discovery.
    makeWrapperArgs = ["--set" "DOTNET_ROOT_${arch}" "${sdk}/share/dotnet"];
  };
in {
  inherit package;

  smokeTest =
    pkgs.runCommand "fsautocomplete-smoke-test" {
      nativeBuildInputs = [package pkgs.neovim-unwrapped];
    } ''
      export HOME="$TMPDIR"
      export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
      test -z "$(command -v dotnet)"
      fsautocomplete --version

      # In a dev shell the project may require a different SDK from the server.
      export PATH="${pkgs.dotnet-sdk_8}/bin:$PATH"
      export DOTNET_ROOT="${pkgs.dotnet-sdk_8}/share/dotnet"
      echo '{"sdk":{"version":"${pkgs.dotnet-sdk_8.version}"}}' > global.json
      cat > Test.fsproj <<'EOF'
      <Project Sdk="Microsoft.NET.Sdk">
        <PropertyGroup><TargetFramework>net8.0</TargetFramework></PropertyGroup>
        <ItemGroup><Compile Include="Library.fs" /></ItemGroup>
      </Project>
      EOF
      printf '%s\n' 'module Library' 'let number : int = "wrong"' > Library.fs
      dotnet restore --source "$DOTNET_ROOT/sdk/$(dotnet --version)/FSharp/library-packs"
      nvim --headless -l ${./nvim/fsautocomplete-test.lua} \
        ${pkgs.vimPlugins.nvim-lspconfig} ${pkgs.vimPlugins.which-key-nvim} ${./nvim/lspconfig.lua}
      mkdir "$out"
    '';
}
