{
  pkgs,
  username,
  whisper,
  ...
}: let
  whisperPkgs = whisper.packages.${pkgs.stdenv.hostPlatform.system};
in {
  imports = [./rider ./modules/safari-widget.nix];

  rider = {
    enable = true;
    username = username;
    dotnet = pkgs.dotnet-sdk_8;
  };

  home.packages = [
    whisperPkgs.default
    whisperPkgs.normalize
    # "Damaged and can't be opened"
    #pkgs.bcompare
    #pkgs.gdb
    #pkgs.handbrake
  ];

  programs.vscode = {
    profiles.default = {
      userSettings = {
        "lean.leanpkgPath" = "/Users/${username}/.elan/toolchains/stable/bin/leanpkg";
        "lean.executablePath" = "/Users/${username}/.elan/toolchains/stable/bin/lean";
        "lean.memoryLimit" = 16384;
        "latex-workshop.view.pdf.viewer" = "tab";
        "lean4.toolchainPath" = "/Users/${username}/.elan/toolchains/leanprover--lean4---nightly-2022-12-16";
        "git.openRepositoryInParentFolders" = "always";
      };
    };
  };

  programs.zsh = {
    shellAliases = {
      cmake = "cmake -DCMAKE_MAKE_PROGRAM=${pkgs.gnumake}/bin/make -DCMAKE_AR=${pkgs.darwin.cctools}/bin/ar -DCMAKE_RANLIB=${pkgs.darwin.cctools}/bin/ranlib -DGMP_INCLUDE_DIR=${pkgs.gmp.dev}/include/ -DGMP_LIBRARIES=${pkgs.gmp}/lib/libgmp.10.dylib";
      ar = "${pkgs.darwin.cctools}/bin/ar";
    };
  };

  home.file.".ssh/config".source = ./ssh.config;
}
