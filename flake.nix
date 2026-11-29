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
              fonts.files = [ "${pkgs.writeText "demo.ttf" "not a real font"}" ];
              home.file.".config/nix-windows/demo.txt".text = "demo\n";
              # An onChange hook is just another store path in the same resource
              # row; the demo tree only has to carry one so the field is
              # serialized by the checks (nothing here is ever applied).
              home.file.".config/nix-windows/demo.txt".onChange =
                pkgs.writeShellScript "nix-windows-demo-onchange" ''
                  echo "demo.txt changed"
                '';
              registry."HKCU\\SOFTWARE\\nix-windows-test"."Demo" = "value";
              winget.packages."7zip.7zip" = { };
              winget.packages."Microsoft.VCRedist.2015+.x64".scope = "machine";
              wsl.config = {
                wsl2 = {
                  networkingMode = "mirrored";
                  autoProxy = false;
                  ignoredPorts = [
                    3000
                    8080
                  ];
                };
                experimental.autoMemoryReclaim = "gradual";
              };
            }
          ];
        };
    in
    {
      inherit lib;

      checks = eachSystem (system: {
        default = (demoHome nixpkgs.legacyPackages.${system}).config.system.build.deploy;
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

      # What `wsl.config` renders to, so a change in the format is visible as
      # the content of `nix build .#wslconfig`'s result.
      packages = eachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          wslconfig = pkgs.writeText "demo.wslconfig" (demoHome pkgs).config.home.file.".wslconfig".text;
        }
      );
    };
}
