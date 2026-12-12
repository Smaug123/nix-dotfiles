# Rider settings, as a read-only layer injected into Rider's own "This computer" layer.
#
# Rider rewrites GlobalSettingsStorage.DotSettings whenever any setting changes, so it must stay a
# normal file that Rider owns. Instead, Home Manager installs our settings at a stable path, and
# activation makes each Rider version's GlobalSettingsStorage.DotSettings mount that file as an
# injected layer (the same thing as Settings Layers -> Add Layer -> Open Settings File in the UI).
# Rider copies the mount forward when it migrates settings to a new version.
#
# The host layer sits above injected layers, so anything changed in Rider's UI overrides these.
{
  pkgs,
  config,
  lib,
  ...
}: let
  cfg = config.rider;
  # Arbitrary, but fixed: it's how inject_layer.py recognises a mount it made earlier.
  layerId = "3DB2F910D4A24A9BAB44F74BDF0B8CD1";
  layerPath = "${config.xdg.configHome}/rider/nix.DotSettings";
  # The real host binary, next to sdk/: Rider finds SDKs relative to it.
  dotnetCli = "${cfg.dotnet}/share/dotnet/dotnet";
  layer =
    pkgs.runCommand "rider-nix.DotSettings" {
      nativeBuildInputs = [pkgs.python3];
    } ''
      if [ ! -x ${dotnetCli} ]; then
        echo "rider.dotnet has no ${dotnetCli}; has the dotnet-sdk layout changed?" >&2
        exit 1
      fi
      substitute ${./nix.DotSettings} "$out" --replace-fail @dotnetCli@ ${dotnetCli}
      python3 -I -c '
      import importlib.util, sys
      spec = importlib.util.spec_from_file_location("il", sys.argv[1])
      il = importlib.util.module_from_spec(spec); spec.loader.exec_module(il)
      parsed = il.parse(open(sys.argv[2], encoding="utf-8").read())
      assert not isinstance(parsed, il.Refuse), parsed
      ' ${./inject_layer.py} "$out"
    '';
in {
  options.rider = {
    enable = lib.mkEnableOption "Nix-managed JetBrains Rider settings";
    dotnet = lib.mkPackageOption pkgs "dotnet-sdk" {};
  };

  config = lib.mkIf cfg.enable {
    xdg.configFile."rider/nix.DotSettings".source = layer;

    home.activation.riderSettingsLayer = lib.hm.dag.entryAfter ["writeBoundary"] ''
      jetbrains=${lib.escapeShellArg "${config.home.homeDirectory}/Library/Application Support/JetBrains"}
      for host in "$jetbrains"/Rider*/resharper-host; do
        # A version directory Rider hasn't populated yet; it migrates from the previous version.
        [ -d "$host" ] || continue
        run ${pkgs.python3}/bin/python3 -I ${./inject_layer.py} \
          "$host/GlobalSettingsStorage.DotSettings" ${layerId} ${lib.escapeShellArg layerPath}
      done
    '';
  };
}
