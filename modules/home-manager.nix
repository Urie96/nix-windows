{
  config,
  lib,
  pkgs,
  treeType,
  homeManager,
  ...
}:
# Reuses Home Manager modules to generate the files of a Windows tree.
#
# Home Manager is only a *generator* here: it is evaluated once, its
# `home.file` set becomes `file` resources, and the runner, the journal and the
# removal of stale resources work exactly as they do for `home.file`. Nothing
# from Home Manager's own activation is imported or built.
let
  inherit (lib) mkOption types;

  cfg = config.homeManager;

  inherit (import ../lib/home-manager.nix { inherit lib; })
    homeManagerFiles
    mkHomeManagerConfiguration
    ;

  emptyRules = lib.filter (r: r == "") (cfg.include ++ cfg.exclude ++ map (m: m.from) cfg.moves);

  nothing = {
    files = { };
    report = { };
    stale = {
      include = [ ];
      exclude = [ ];
      moves = [ ];
    };
  };

  evaluated = mkHomeManagerConfiguration {
    inherit
      homeManager
      pkgs
      ;
    modules = cfg.modules;
    username = cfg.username;
    homeDirectory = cfg.homeDirectory;
    inherit (cfg) stateVersion extraSpecialArgs;
  };

  result =
    if cfg.modules == [ ] then
      nothing
    else
      homeManagerFiles {
        config = evaluated.config;
        inherit (cfg) include exclude moves;
      };

  # The same key convention as modules/files.nix on purpose: a path that moves
  # from `home.file` to Home Manager keeps its identity, so the journal records
  # it as updated rather than as removed and re-added.
  items = lib.mapAttrsToList (rel: file: {
    kind = "file";
    key = "file:${rel}";
    target = "${config.home.directory}/${rel}";
    inherit (file) source;
  }) result.files;

  # Both mechanisms write the same kind of resource, so a path claimed twice is
  # a configuration mistake with an obvious fix; the generic duplicate-key check
  # in modules/activation.nix would report it without saying who else writes it.
  clashes = lib.filter (rel: config.home.file ? ${rel}) (lib.attrNames result.files);

  batch =
    if homeManager == null then
      throw ''
        nix-windows: homeManager.modules is set, but no Home Manager was passed
        to the tree. Pass the instance explicitly, like `pkgs`:

          inputs.nix-windows.lib.mkWindowsHome {
            ...
            homeManager = inputs.home-manager;
          }

        and keep it on the same nixpkgs as this tree's `pkgs`:

          inputs.home-manager.inputs.nixpkgs.follows = "nixpkgs";
      ''
    else if treeType != "home" then
      throw "nix-windows: homeManager only exists in windowsHomeConfigurations; its files go into the Windows user profile"
    else if cfg.username == null then
      throw "nix-windows: homeManager.username is empty and the tree name carries no user part to derive it from"
    else if cfg.stateVersion == null then
      throw "nix-windows: homeManager.stateVersion is required; it is Home Manager's own state version (\"26.05\", ...), not this repository's"
    else if emptyRules != [ ] then
      throw "nix-windows: homeManager has an empty include/exclude/moves prefix, which would match every path"
    else if result.stale.include != [ ] then
      throw "nix-windows: homeManager.include matches nothing: ${lib.concatStringsSep ", " result.stale.include}"
    else if result.stale.moves != [ ] then
      throw "nix-windows: homeManager.moves.from matches nothing: ${
        lib.concatStringsSep ", " (map (m: m.from) result.stale.moves)
      }"
    else if clashes != [ ] then
      throw "nix-windows: homeManager and home.file both write ${lib.concatStringsSep ", " clashes}; keep one of them"
    else
      [
        {
          name = "home-manager";
          # herdr-app installs itself into .config/herdr-app before its settings
          # are written, exactly like the "files" batch.
          after = [ "herdr-app" ];
          items = items;
        }
      ];
in
{
  options.homeManager = {
    modules = mkOption {
      type = types.listOf types.deferredModule;
      default = [ ];
      example = lib.literalExpression ''
        [ self.homeModules.wezterm ]
      '';
      description = ''
        Home Manager modules to evaluate for this tree. Everything they put into
        `home.file` -- including the `xdg.*File` options, which Home Manager
        merges into it -- becomes a `file` resource.

        The modules are evaluated once per tree, in Home Manager's own module
        system, with a Home Manager identity derived from the tree. Only their
        file generation is used: `home.packages`, `home.sessionVariables` and
        `home.activation` are ignored, and nothing Home Manager would activate
        is built.

        Home Manager is evaluated for a Linux platform, because that is the only
        one it knows. A module that has to generate different content for
        Windows should branch on the `targetPlatform` special argument, which
        this repository sets to `"windows"`, instead of on
        `pkgs.stdenv.hostPlatform`.
      '';
    };

    include = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = lib.literalExpression ''
        [ ".config/wezterm" ]
      '';
      description = ''
        Home relative path prefixes to take even when `exclude` covers them.
        This is the only way to express "everything below a directory, except
        these files" without dropping the whole directory.

        Matching is on whole path segments: `.config/git` covers
        `.config/git/config` but not `.config/gitlab`, and a path that names a
        file covers that file only.

        An entry that matches no file at all is an error, because it expresses
        the intent to have a specific file.
      '';
    };

    exclude = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = lib.literalExpression ''
        [ ".config/fish" ]
      '';
      description = ''
        Home relative path prefixes not to take, with the same segment matching
        as `include`. Useful to drop the parts of a reused module that only have
        a meaning on Linux.

        Only reported, never an error, when an entry matches no file: an
        exclusion that has become unnecessary cannot break anything, and
        erroring would make deleting a reused module a two step operation.

        The defaults below cover what Home Manager emits for every
        configuration, whether or not a module asked for it; `include` can take
        any of it back.
      '';
    };

    moves = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            from = mkOption {
              type = types.str;
              description = "Home relative path prefix to rewrite.";
            };
            to = mkOption {
              type = types.str;
              description = ''
                Replacement for `from`. Empty moves the subtree to the top of
                the Windows home directory.
              '';
            };
          };
        }
      );
      default = [ ];
      example = lib.literalExpression ''
        [ { from = ".local/share"; to = "AppData/Local"; } ]
      '';
      description = ''
        Rewrites for the files that are taken, applied to the surviving files
        only. The first matching entry wins.

        The reason this exists: Home Manager's layout is the XDG one, and a
        Windows program looks in `%APPDATA%` / `%LOCALAPPDATA%` as often as it
        looks in `.config`.

        An entry that matches no file is an error.
      '';
    };

    username = mkOption {
      type = types.nullOr types.str;
      default = config.user;
      description = ''
        User name handed to Home Manager. Defaults to the Windows user of the
        tree. Only Home Manager's own identity uses it; no Windows path is
        derived from it.
      '';
    };

    homeDirectory = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Home directory handed to Home Manager, defaulting to
        `"/home/<username>"`. Home Manager strips this prefix off `home.file`
        names, and nothing else uses it: where a file ends up on Windows is
        decided by this tree, not by Home Manager.
      '';
    };

    stateVersion = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "26.05";
      description = ''
        Home Manager's own `home.stateVersion`, which selects the defaults its
        modules generate. Required when `modules` is not empty, and unrelated to
        the state version of any NixOS configuration.
      '';
    };

    extraSpecialArgs = mkOption {
      type = types.lazyAttrsOf types.unspecified;
      default = { };
      example = lib.literalExpression ''
        { inherit self inputs; }
      '';
      description = ''
        Extra arguments for the Home Manager modules, for modules that are
        reused and expect the same arguments on both sides. `targetPlatform`
        (`"windows"`) is always added and cannot be overridden here.
      '';
    };

    files = mkOption {
      type = types.attrsOf types.str;
      readOnly = true;
      description = ''
        What happened to every Home Manager file, keyed by its home relative
        path before `moves`: `"in"`, `"in, moved to <path>"`, or
        `"excluded by <rule>"`. Entries with `enable = false` do not appear.

        Exists to be read with `nix eval` when a program on the Windows side
        cannot find the file a reused module was supposed to write.

        ```
        nix eval .#windowsHomeConfigurations."<user>@<host>".config.homeManager.files
        ```
      '';
    };

    stale-excludes = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      description = ''
        `homeManager.exclude` entries that matched no file. Reported instead of
        rejected, so that dropping a reused module never blocks evaluation.
      '';
    };
  };

  config = lib.mkMerge [
    {
      # Home Manager emits the two `.keep` files and the systemd and
      # environment.d units for every configuration; none of them means
      # anything on Windows. `include` can take any of them back. Declared in
      # `config` and not as the option's default, so that a module adding an
      # exclusion of its own extends the list instead of replacing it.
      homeManager.exclude = [
        ".cache"
        ".local/share"
        ".local/state"
        ".config/environment.d"
        ".config/systemd"
      ];

      homeManager.files = result.report;
      homeManager.stale-excludes = result.stale.exclude;
    }

    (lib.mkIf (cfg.modules != [ ]) {
      _resourceBatches = batch;
    })
  ];
}
