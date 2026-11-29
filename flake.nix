{
  description = "Declarative management of the Windows side of a WSL2 machine";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" ];
      eachSystem = nixpkgs.lib.genAttrs systems;
      lib = import ./lib { inherit (nixpkgs) lib; };

      # Every check only builds the deploy script; nothing is ever applied.
      # The demo trees deliberately use a fake font file so `nix flake check`
      # does not have to build a 300 MB font package.
      demoHome =
        pkgs:
        lib.mkWindowsHome {
          name = "demo@wsl";
          inherit pkgs;
          flakeRev = "check";
          modules = [
            {
              windows.fonts.files = [ "${pkgs.writeText "demo.ttf" "not a real font"}" ];
              windows.home.file.".config/nix-windows/demo.txt".text = "demo\n";
              windows.registry."HKCU\\SOFTWARE\\nix-windows-test"."Demo" = "value";
            }
          ];
        };
    in
    {
      inherit lib;

      checks = eachSystem (system: {
        default =
          (demoHome nixpkgs.legacyPackages.${system}).config.system.build.deploy;
        empty-home =
          (lib.mkWindowsHome {
            name = "demo@wsl";
            pkgs = nixpkgs.legacyPackages.${system};
          }).config.system.build.deploy;
        empty-system =
          (lib.mkWindows {
            name = "demo";
            pkgs = nixpkgs.legacyPackages.${system};
          }).config.system.build.deploy;
      });

      formatter = eachSystem (system: nixpkgs.legacyPackages.${system}.nixfmt-rfc-style);
    };
}
