{
  pkgs,
  home,
}: let
  waybar = home.programs.waybar.package;
  bar = home.programs.waybar.settings."bar-0";
  playerctld = home.systemd.user.services.playerctld.Service;
  python = pkgs.python3.withPackages (ps: [ps.python-dbusmock ps.pygobject3 ps.pyatspi]);
  session = pkgs.writeShellScript "waybar-session" ''
    set -e
    # Use the pinned Waybar's headless Sway and accessibility test helpers.
    source ${waybar.src}/test/smoke/lib.sh
    SMOKE_A11Y=1
    smoke::setup
    smoke::start_compositor
    trap 'cat ./*.log; smoke::log; smoke::stop' EXIT

    path=/org/mpris/MediaPlayer2
    iface=org.mpris.MediaPlayer2.Player
    players=()
    start_player() {
      local name=org.mpris.MediaPlayer2.$1 status=$2 artist=$3
      python3 -m dbusmock --session "$name" "$path" "$iface" > "$name.log" &
      players+=("$!")
      gdbus wait --session --timeout 10 "$name"
      local add=(gdbus call --session -d "$name" -o "$path" -m org.freedesktop.DBus.Mock.AddProperties)
      "''${add[@]}" org.mpris.MediaPlayer2 "{'Identity': <'$1'>, 'HasTrackList': <true>}"
      "''${add[@]}" org.mpris.MediaPlayer2.TrackList "{'Tracks': <@ao []>}"
      "''${add[@]}" org.mpris.MediaPlayer2.Playlists "{'PlaylistCount': <uint32 0>}"
      "''${add[@]}" "$iface" "{'PlaybackStatus': <'$status'>, 'Position': <int64 0>,
        'Metadata': <{'xesam:artist': <['$artist']>}>}"
    }
    start_player spotify Playing 'A & B'
    start_player other Paused 'Other player'

    ${builtins.head playerctld.ExecStart} > playerctld.log 2>&1 &
    daemon=$!
    gdbus wait --session --timeout 10 ${playerctld.BusName}
    smoke::launch_waybar ${home.xdg.configFile."waybar/config".source} \
      ${home.xdg.configFile."waybar/style.css".source} 0
    read_label() {
      python3 ${waybar.src}/test/smoke/a11y.py --timeout 15 --showing "$@"
    }
    set_player() {
      gdbus call --session -d "org.mpris.MediaPlayer2.$1" -o "$path" \
        -m org.freedesktop.DBus.Properties.Set "$iface" "$2" "$3"
    }
    read_label "  A & B"
    set_player spotify Metadata \
      "<{'xesam:artist': <['A & B']>, 'xesam:title': <'One < Two & Three'>}>"
    read_label "A & B - One < Two & Three"
    set_player spotify Metadata "<{'xesam:title': <'Title only'>}>"
    set_player spotify PlaybackStatus "<'Paused'>"
    read_label " Title only"
    set_player spotify PlaybackStatus "<'Playing'>"
    read_label " Title only"
    set_player spotify PlaybackStatus "<'Paused'>"
    set_player other PlaybackStatus "<'Playing'>"
    read_label " Other player"
    # A stopped player can stay on the bus and keep its last metadata.
    set_player other PlaybackStatus "<'Stopped'>"
    read_label --absent "" "Other player"
    set_player other PlaybackStatus "<'Playing'>"
    read_label " Other player"
    trap - EXIT
    smoke::stop
    kill "$daemon" "''${players[@]}"
  '';
in
  assert pkgs.lib.assertMsg (!(builtins.elem "keyboard-state" (bar.modules-left ++ bar.modules-center ++ bar.modules-right)))
  "Waybar must run without access to raw keyboard devices";
    pkgs.runCommand "waybar-test" {
      nativeBuildInputs = [
        waybar
        python
        pkgs.sway-unwrapped
        pkgs.dbus
        pkgs.glib
        pkgs.gobject-introspection
        pkgs.at-spi2-core
      ];
      FONTCONFIG_FILE = pkgs.makeFontsConf {fontDirectories = [pkgs.dejavu_fonts pkgs.font-awesome];};
    } ''
      export HOME="$TMPDIR"
      export XDG_DATA_DIRS="${pkgs.at-spi2-core}/share"
      timeout 60 dbus-run-session --config-file=${pkgs.dbus}/share/dbus-1/session.conf -- ${session}
      mkdir "$out"
    ''
