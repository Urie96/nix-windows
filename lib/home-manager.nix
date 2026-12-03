{ lib }:
# Home Manager as a generator, nothing more.
#
# A Windows tree never runs Home Manager's activation: it takes the files Home
# Manager *would* link into a home directory and turns them into ordinary
# `file` resources, so `plan`, `check`, `apply`, the journal and the deletion
# of stale files all keep working the way they do for `home.file`.
#
# Nothing in this file writes to the Windows side; it only maps data.
let
  inherit (builtins)
    attrNames
    filter
    foldl'
    length
    ;

  inherit (lib)
    concatStringsSep
    drop
    elem
    findFirst
    hasPrefix
    optional
    splitString
    take
    ;

  # A home relative path as a list of segments. Matching on segments instead of
  # on the string is what keeps ".config/git" from also matching
  # ".config/gitlab", and what makes a leaf path (".gitconfig") select that one
  # file and nothing else.
  segments = path: filter (s: s != "") (splitString "/" path);

  isUnder =
    prefix: path:
    let
      p = segments prefix;
      s = segments path;
    in
    length p <= length s && take (length p) s == p;

  # `from` replaced by `to`, segment by segment. An empty `to` moves the
  # subtree to the top of the home directory.
  rewrite =
    from: to: path:
    let
      p = segments from;
      s = segments path;
    in
    concatStringsSep "/" (segments to ++ drop (length p) s);
in
{
  # Evaluates Home Manager once for a tree. This only exists to satisfy Home
  # Manager's required options and to keep the caller from repeating them; the
  # result is used for file contents and for nothing else.
  #
  # `homeManager` is passed in rather than imported here for the same reason
  # `pkgs` is: importing either one would evaluate a second copy of nixpkgs,
  # give the generated files different store paths, and turn every apply into a
  # rewrite of bytes that are already there.
  mkHomeManagerConfiguration =
    {
      homeManager,
      pkgs,
      modules ? [ ],
      username,
      homeDirectory ? null,
      stateVersion,
      extraSpecialArgs ? { },
    }:
    homeManager.lib.homeManagerConfiguration {
      inherit pkgs;
      modules = modules ++ [
        {
          # Home Manager needs an identity even when only its file generation is
          # used. None of it decides a path on the Windows side: the tree maps a
          # home relative path onto %USERPROFILE%, and `homeDirectory` is only
          # the prefix `home.file` names are stripped of.
          home = {
            inherit
              username
              stateVersion
              ;
            homeDirectory = if homeDirectory == null then "/home/${username}" else homeDirectory;
            enableNixpkgsReleaseCheck = false;
          };
        }
      ];
      # Home Manager is evaluated for a Linux platform, because that is what it
      # knows. Reused modules that have to generate different content for
      # Windows branch on this instead of on `pkgs.stdenv.hostPlatform`.
      extraSpecialArgs = extraSpecialArgs // {
        targetPlatform = "windows";
      };
    };

  # The mapping itself: one Home Manager file set in, `home.file` entries out.
  #
  #   config   the evaluated Home Manager configuration
  #   include  path prefixes that are always taken, even when an exclusion
  #            covers them (the only way to express "everything but X, except Y")
  #   exclude  path prefixes that are not taken
  #   moves    `{ from, to; }` prefixes applied to the files that survive
  #
  # Everything is taken unless it is excluded: the point of the exercise is to
  # reuse a module, and a module's file names are not something the caller
  # should have to enumerate. `include` / `exclude` are two lists rather than
  # one rule list because they are merged across modules, and only lists that
  # commute can be merged without a module order deciding the outcome.
  homeManagerFiles =
    {
      config,
      include ? [ ],
      exclude ? [ ],
      moves ? [ ],
    }:
    let
      entries = config.home.file;

      # Home Manager's own identity for a source: text entries are already a
      # store path, plain paths are copied into the store with the same name
      # Home Manager's own `home-files` uses, so a file that Home Manager would
      # have linked in a WSL home directory and the file written here are the
      # same store path and compare equal.
      sourceOf = config.lib.file.sourceStorePath;

      # `enable = false` is how a module withdraws a file without removing the
      # option. Home Manager ignores those entries, so this does too.
      enabled = filter (n: entries.${n}.enable) (attrNames entries);

      step =
        acc: name:
        let
          entry = entries.${name};
          rel = entry.target;
          includedBy = findFirst (r: isUnder r rel) null include;
          excludedBy = findFirst (r: isUnder r rel) null exclude;
          # An exclusion is what says "this file is not ours at all", so it is
          # decided before anything else is validated: a directory or a path
          # outside the home directory that is not copied must not fail
          # evaluation.
          dropped = excludedBy != null && includedBy == null;
          movedBy = findFirst (m: isUnder m.from rel) null moves;
          moved = !dropped && movedBy != null;
          target = if moved then rewrite movedBy.from movedBy.to rel else rel;
        in
        if dropped then
          acc
          // {
            report = acc.report // {
              ${rel} = "excluded by ${excludedBy}";
            };
            usedExclude = acc.usedExclude ++ [ excludedBy ];
          }
        else if entry.recursive then
          throw (
            "nix-windows: home-manager file \"${rel}\" is a directory (recursive = true); only single files are supported. "
            + "Add \"${rel}\" to homeManager.exclude, or write it with home.file if it has to exist on Windows."
          )
        else if hasPrefix "/" rel then
          throw (
            "nix-windows: home-manager file \"${rel}\" lies outside the home directory, which has no Windows counterpart. "
            + "Add \"${rel}\" to homeManager.exclude."
          )
        else if acc.origin ? ${target} then
          throw (
            "nix-windows: home-manager maps both \"${acc.origin.${target}}\" and \"${rel}\" onto \"${target}\" "
            + "(one of them through homeManager.moves); a Windows path can only have one source."
          )
        else
          acc
          // {
            files = acc.files // {
              ${target} = {
                source = sourceOf entry;
              };
            };
            origin = acc.origin // {
              ${target} = rel;
            };
            report = acc.report // {
              ${rel} = if moved then "in, moved to ${target}" else "in";
            };
            usedInclude = acc.usedInclude ++ optional (includedBy != null) includedBy;
            usedMoves = acc.usedMoves ++ optional moved movedBy.from;
          };

      decided = foldl' step {
        files = { };
        origin = { };
        report = { };
        usedInclude = [ ];
        usedExclude = [ ];
        usedMoves = [ ];
      } enabled;

      emptyRules = filter (r: r == "") (include ++ exclude ++ map (m: m.from) moves);
    in
    if emptyRules != [ ] then
      throw "nix-windows: home-manager has an empty include/exclude/moves prefix, which would match every path"
    else
      {
        # `{ <home relative path> = { source; }; }`, ready to be spread into
        # `home.file` or serialised as `file` resources.
        files = decided.files;

        # Every entry that was looked at, and what happened to it. Keys are
        # Home Manager's own paths (before `moves`), so they can be compared
        # with `nix eval` of the Home Manager configuration.
        report = decided.report;

        # Rules that matched nothing. An exclusion that matches nothing is only
        # reported (it cannot break anything); `include` and `moves` are
        # rejected by the module, because they express "I want this file" and
        # silently getting nothing is the failure mode worth catching.
        stale = {
          include = filter (r: !(elem r decided.usedInclude)) include;
          exclude = filter (r: !(elem r decided.usedExclude)) exclude;
          moves = filter (m: !(elem m.from decided.usedMoves)) moves;
        };
      };
}
