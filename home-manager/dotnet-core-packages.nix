{pkgs}: let
  dotnet = pkgs.dotnetCorePackages;
in
  # The pinned ARM Linux bootstrap lacks dotnet-sdk-10.0.115-linux-arm64.
  # Both the .NET 10 and 11 SDK builds depend on it.
  dotnet
  // pkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "aarch64-linux") {
    sdk_10_0 = dotnet.sdk_10_0-bin;
    sdk_11_0 = dotnet.sdk_11_0-bin;
  }
