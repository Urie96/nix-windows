{
  description = "Declarative management of the Windows side of a WSL2 machine";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" ];
      eachSystem = nixpkgs.lib.genAttrs systems;
      # nix-windows' own library (tree constructors and the Home Manager
      # mapping), plus nixpkgs' lib under its own name for the checks.
      lib = import ./lib { inherit (nixpkgs) lib; };
      nixlib = nixpkgs.lib;

      # nix-windows does not depend on Home Manager: a tree receives its
      # instance the same way it receives `pkgs`, so the consumer decides which
      # one is evaluated. The checks therefore use a stand-in that is shaped
      # like the result of `homeManagerConfiguration` for the two attributes the
      # mapping reads: `config.home.file` and `config.lib.file.sourceStorePath`.
      stubHomeManager =
        pkgs:
        let
          text = name: pkgs.writeText "stub-${name}" "${name}\n";
          file = target: source: {
            enable = true;
            inherit target source;
            recursive = false;
          };
        in
        {
          lib.homeManagerConfiguration =
            args:
            let
              # The identity this repository hands to Home Manager is the last
              # module in the list; the stand-in checks it the way Home Manager
              # would, because a null home directory is what a missing default
              # looks like and the stub would otherwise hide it.
              identity = (nixpkgs.lib.last args.modules).home;
            in
            if identity.homeDirectory == null || identity.stateVersion == null then
              throw "stub home-manager: the tree has to pass an absolute home directory and a state version"
            else
              {
                config = {
                  lib.file.sourceStorePath = entry: entry.source;
                  home.file = {
                    # What Home Manager emits for every configuration, whether or
                    # not a module asked for it: the default exclusions of
                    # modules/home-manager.nix have to swallow all of it.
                    ".cache/.keep" = file ".cache/.keep" (text "cache-keep");
                    ".local/state/.keep" = file ".local/state/.keep" (text "state-keep");
                    ".config/environment.d/10-home-manager.conf" = file ".config/environment.d/10-home-manager.conf" (
                      text "environment-d"
                    );
                    ".config/systemd/user/tray.target" = file ".config/systemd/user/tray.target" (text "tray");
                    ".local/share/leftover/data" = file ".local/share/leftover/data" (text "data");
                    # An ordinary program configuration: taken.
                    ".config/wezterm/wezterm.lua" = file ".config/wezterm/wezterm.lua" (text "wezterm");
                    # Excluded by a rule the demo tree writes itself.
                    ".config/fish/config.fish" = file ".config/fish/config.fish" (text "fish");
                    # Rewritten out of the XDG layout by `homeManager.moves`.
                    ".config/appdata/settings.json" = file ".config/appdata/settings.json" (text "appdata");
                    # `enable = false` is how a module withdraws a file.
                    ".config/off.conf" = file ".config/off.conf" (text "off") // {
                      enable = false;
                    };
                  };
                };
              };
        };

      # Every check only builds the deploy script; nothing is ever applied.
      # The demo trees deliberately use a fake font file so `nix flake check`
      # does not have to build a 300 MB font package.
      demoHome =
        pkgs:
        lib.mkWindowsHome {
          name = "demo@wsl";
          inherit pkgs;
          flakeRev = "check";
          homeManager = stubHomeManager pkgs;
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

              # One reused Home Manager module, one exclusion and one rewrite:
              # enough for the deploy script to carry `file` resources that the
              # tree did not declare itself.
              homeManager.modules = [ { home.file.".config/unused".text = "unused"; } ];
              homeManager.exclude = [ ".config/fish" ];
              homeManager.moves = [
                {
                  from = ".config/appdata";
                  to = "AppData/Roaming/appdata";
                }
              ];
              homeManager.stateVersion = "26.05";
              homeManager.extraSpecialArgs = { inherit self; };
            }
          ];
        };
    in
    {
      inherit lib;

      checks = eachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};

          tree = demoHome pkgs;
          report = tree.config.homeManager.files;
          itemKeys = map (i: i.key) (nixlib.concatMap (b: b.items) tree.config._resourceBatches);

          # The mapping is a pure function, so its edge cases are tested without
          # Home Manager and without a tree.
          fakeHome = files: {
            lib.file.sourceStorePath = entry: entry.source;
            home.file = files;
          };
          fakeFile = target: {
            enable = true;
            inherit target;
            source = "source-of-${target}";
            recursive = false;
          };
          mapped = lib.homeManagerFiles {
            config = fakeHome {
              ".cache/.keep" = fakeFile ".cache/.keep";
              ".cache/keep-me" = fakeFile ".cache/keep-me";
              ".config/git/config" = fakeFile ".config/git/config";
              ".config/gitlab/x" = fakeFile ".config/gitlab/x";
              ".config/wezterm/wezterm.lua" = fakeFile ".config/wezterm/wezterm.lua";
              ".local/share/x/y" = fakeFile ".local/share/x/y";
              ".config/off" = fakeFile ".config/off" // {
                enable = false;
              };
            };
            include = [ ".cache/keep-me" ];
            exclude = [
              ".cache"
              ".config/git"
              ".local/share"
              ".config/stale"
            ];
            moves = [
              {
                from = ".local/share";
                to = "AppData/Local";
              }
            ];
          };
          recursed = lib.homeManagerFiles {
            config = fakeHome {
              ".config/nvim" = fakeFile ".config/nvim" // {
                recursive = true;
              };
            };
          };
          collided = lib.homeManagerFiles {
            config = fakeHome {
              ".config/a/x" = fakeFile ".config/a/x";
              ".config/b/x" = fakeFile ".config/b/x";
            };
            moves = [
              {
                from = ".config/a";
                to = ".config/b";
              }
            ];
          };
          throws = expr: !(builtins.tryEval (builtins.deepSeq expr true)).success;

          withoutHomeManager = lib.mkWindowsHome {
            name = "demo@wsl";
            inherit pkgs;
            modules = [ { homeManager.modules = [ { } ]; } ];
          };
        in
        {
          default = tree.config.system.build.deploy;

          empty-home =
            (lib.mkWindowsHome {
              name = "demo@wsl";
              inherit pkgs;
            }).config.system.build.deploy;

          empty-system =
            (lib.mkWindows {
              name = "demo";
              inherit pkgs;
            }).config.system.build.deploy;

          # The mapping, one assertion per rule that is easy to get wrong.
          home-manager-mapping =
            assert nixlib.assertMsg (
              mapped.files ? ".config/wezterm/wezterm.lua"
            ) "a file Home Manager generates has to be taken";
            assert nixlib.assertMsg (
              !(mapped.files ? ".cache/.keep")
            ) "an excluded directory has to drop its files";
            assert nixlib.assertMsg (mapped.files ? ".cache/keep-me") "include has to win over exclude";
            assert nixlib.assertMsg (
              !(mapped.files ? ".config/git/config")
            ) "an exclude rule has to drop the subtree below it";
            assert nixlib.assertMsg (
              mapped.files ? ".config/gitlab/x"
            ) "exclude has to match whole path segments, not string prefixes";
            assert nixlib.assertMsg (!(mapped.files ? ".config/off")) "enable = false has to be ignored";
            assert nixlib.assertMsg (
              mapped.files.".config/wezterm/wezterm.lua".source == "source-of-.config/wezterm/wezterm.lua"
            ) "the source of a file has to come from Home Manager";
            assert nixlib.assertMsg (
              mapped.report.".cache/.keep" == "excluded by .cache"
            ) "the report has to name the rule that dropped a file";
            assert nixlib.assertMsg (
              mapped.stale.exclude == [ ".config/stale" ]
            ) "an exclude that matches nothing has to be reported, not rejected";
            assert nixlib.assertMsg (
              mapped.stale.include == [ ]
            ) "an include that matched must not be reported as stale";
            assert nixlib.assertMsg (throws recursed.files)
              "a recursive (directory) file has to be rejected at evaluation time";
            assert nixlib.assertMsg (throws collided.files)
              "two Home Manager files mapped onto one Windows path have to be rejected";
            assert nixlib.assertMsg (throws
              (lib.homeManagerFiles {
                config = fakeHome { ".config/x" = fakeFile ".config/x"; };
                exclude = [ "" ];
              }).files
            ) "an empty rule has to be rejected";
            assert nixlib.assertMsg (throws withoutHomeManager.config.system.build.deploy.drvPath)
              "a tree that uses homeManager.modules without a Home Manager instance has to be rejected";
            pkgs.writeText "nix-windows-home-manager-mapping" (
              nixlib.concatStringsSep "\n" (nixlib.mapAttrsToList (k: v: "${k}\t${v}") mapped.report) + "\n"
            );

          # The same decisions, but through the tree options, with the resource
          # rows the deploy script is built from.
          home-manager-tree =
            assert nixlib.assertMsg (nixlib.elem "file:.config/wezterm/wezterm.lua" itemKeys)
              "a Home Manager file has to become a file resource";
            assert nixlib.assertMsg (
              !(nixlib.elem "file:.config/fish/config.fish" itemKeys)
            ) "homeManager.exclude has to reach the resource list";
            assert nixlib.assertMsg (
              !(nixlib.elem "file:.cache/.keep" itemKeys)
            ) "the default exclusions have to drop what Home Manager always emits";
            assert nixlib.assertMsg (nixlib.elem "file:AppData/Roaming/appdata/settings.json" itemKeys)
              "homeManager.moves has to rewrite the target path";
            assert nixlib.assertMsg (
              !(nixlib.elem "file:.config/off.conf" itemKeys)
            ) "enable = false has to reach the resource list as well";
            assert nixlib.assertMsg (
              report.".config/fish/config.fish" == "excluded by .config/fish"
            ) "home-manager.files has to name the rule from the tree as well";
            pkgs.writeText "nix-windows-home-manager-tree" (nixlib.concatStringsSep "\n" itemKeys + "\n");
        }
      );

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
