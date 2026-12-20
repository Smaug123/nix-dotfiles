# Run the real host modules, including Home Manager and the local observability stack.
# Only the physical hardware is replaced; the test driver supplies disks and networking.
{
  pkgs,
  modules,
}:
pkgs.testers.runNixOSTest {
  name = "capybara";

  # The host modules configure nixpkgs (including unfree packages) themselves.
  node.pkgsReadOnly = false;

  nodes.capybara = {pkgs, ...}: {
    imports = modules;
    disabledModules = [../hardware/capybara.nix];

    virtualisation = {
      memorySize = 6144;
      cores = 4;
      diskSize = 8192;
    };
    environment.systemPackages = [pkgs.jq];
  };

  testScript = builtins.readFile ./capybara-vm.py;
}
