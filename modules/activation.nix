{
  config,
  lib,
  pkgs,
  name,
  flakeRev,
  ...
}:
let
  inherit (lib)
    concatMap
    concatMapStringsSep
    concatStringsSep
    escapeShellArg
    filter
    hasInfix
    head
    length
    listToAttrs
    map
    nameValuePair
    optional
    replaceStrings
    toUpper
    ;

  cfg = config;

  # ── ordering ──────────────────────────────────────────────────────────────
  # Batches are ordered by `after` / `before`, the same idea as home-manager's
  # `home.activation.<name>.{after,before}`. A dependency naming a batch that
  # does not exist is ignored, so disabling a feature never leaves a dangling
  # edge behind. Names are visited in alphabetical order, which keeps the
  # result stable for a given set of batches.
  batchList = cfg._resourceBatches;

  byName = listToAttrs (map (b: nameValuePair b.name b) batchList);

  duplicateBatches = filter (n: length (filter (b: b.name == n) batchList) > 1) (map (b: b.name) batchList);

  depsOf =
    n:
    filter (d: byName ? ${d}) (
      byName.${n}.after
      ++ concatMap (other: optional (lib.elem n byName.${other}.before) other) (lib.attrNames byName)
    );

  sortedNames =
    let
      names = lib.attrNames byName;
      step =
        done:
        if length done >= length names then
          done
        else if duplicateBatches != [ ] then
          throw "nix-windows: duplicate resource batch name(s): ${concatStringsSep ", " duplicateBatches}"
        else
          let
            ready = filter (n: !(lib.elem n done) && lib.all (d: lib.elem d done) (depsOf n)) names;
          in
          if ready == [ ] then
            throw "nix-windows: `after` / `before` between resource batches form a cycle; left over: ${
              concatStringsSep ", " (filter (n: !(lib.elem n done)) names)
            }"
          else
            step (done ++ [ (head ready) ]);
    in
    step [ ];

  orderedItems = concatMap (n: byName.${n}.items) sortedNames;

  # ── serialisation ─────────────────────────────────────────────────────────
  # The resource list is shipped as a data file, not as shell code: the runner
  # stays a plain, shellcheckable script and the semantics of each kind live in
  # exactly one place.
  #
  # The separator is the ASCII unit separator (0x1f), not a tab: bash treats a
  # tab in IFS as whitespace and collapses runs of it, which would silently eat
  # the empty fields (a script resource with no probe, for example).
  sep = builtins.fromJSON ''"\u001f"'';
  requireField =
    item: field: value:
    if value == null then
      throw "nix-windows: resource \"${item.key}\" (kind = ${item.kind}) is missing `${field}`"
    else
      value;

  # A plain path (as opposed to a derivation output) carries no dependency: the
  # string written into the data file would point at a store path that nothing
  # builds. `builtins.path` copies it into the store, which also makes an
  # unreadable source (for example an untracked file in a git flake) fail at
  # evaluation time instead of at plan time.
  storeCopy =
    value:
    if builtins.isPath value then
      builtins.path {
        path = value;
        name = baseNameOf (toString value);
      }
    else
      value;

  safe =
    item: field: value:
    if hasInfix sep value || hasInfix "\n" value then
      throw "nix-windows: resource \"${item.key}\" has a separator or newline in `${field}`, which the journal format cannot represent"
    else
      value;

  fieldsOf =
    item:
    let
      empty = [
        ""
        ""
        ""
      ];
      out =
        if item.kind == "file" then
          [
            "file"
            item.key
            (requireField item "target" item.target)
            (toString (storeCopy (requireField item "source" item.source)))
            (if item.onChange == null then "" else toString (storeCopy item.onChange))
          ]
          ++ [
            ""
            ""
          ]
        else if item.kind == "registry" then
          [
            "registry"
            item.key
            (requireField item "regKey" item.regKey)
            (requireField item "regName" item.regName)
            (requireField item "regType" item.regType)
            (requireField item "regValue" item.regValue)
            ""
          ]
        else if item.kind == "winget" then
          [
            "winget"
            item.key
            (requireField item "packageId" item.packageId)
            (if item.packageSource == null then "" else item.packageSource)
            (if item.packageScope == null then "" else item.packageScope)
            ""
            ""
          ]
        else
          [
            "script"
            item.key
            (if item.probe == null then "" else item.probe)
            (toString (storeCopy (requireField item "script" item.script)))
          ]
          ++ empty;
    in
    map (safe item "field") out;

  duplicateKeys = filter (k: length (filter (i: i.key == k) orderedItems) > 1) (map (i: i.key) orderedItems);

  # ── winget ──────────────────────────────────────────────
  # `winget export` writes its JSON to a Windows path, so the same temporary
  # file has to be named twice: once the way WSL sees it, once the way winget
  # does. A fixed name per tree is enough -- two runs of the same tree want the
  # same file, and it is overwritten every run.
  hasWinget = filter (i: i.kind == "winget") orderedItems != [ ];

  # A machine wide install goes through PowerShell, which needs winget.exe as a
  # Windows path and not as a WSL one. Forced only when such a resource exists,
  # so a tree that installs into the user's profile alone never has to express
  # its winget path twice.
  hasMachineWinget = filter (i: i.kind == "winget" && i.packageScope == "machine") orderedItems != [ ];

  # Windows style path of a WSL path below a drive mount. Only the drive letter
  # turns one into the other; there is no `wslpath` at run time.
  toWindowsPath =
    path:
    let
      parts = builtins.match "/mnt/([A-Za-z])/(.*)" path;
    in
    if parts == null then
      throw "nix-windows: cannot express ${path} as a Windows path (expected /mnt/<drive>/...)"
    else
      "${toUpper (builtins.elemAt parts 0)}:\\"
      + replaceStrings [ "/" ] [ "\\" ] (builtins.elemAt parts 1);

  exportName = "nix-windows-${replaceStrings [ "/" "\\" " " ] [ "-" "-" "-" ] name}-winget.json";

  exportFile = if hasWinget then "${cfg.localAppData}/Temp/${exportName}" else "";

  exportFileWindows =
    if hasWinget then "${toWindowsPath "${cfg.localAppData}/Temp"}\\${exportName}" else "";

  wingetWindows =
    if hasMachineWinget && cfg.winget.executable != null then
      toWindowsPath cfg.winget.executable
    else
      "";

  dataFile = pkgs.writeText "nix-windows-${name}-resources.tsv" (
    if duplicateKeys != [ ] then
      throw "nix-windows: duplicate resource key(s): ${concatStringsSep ", " duplicateKeys}"
    else
      concatMapStringsSep "\n" (i: concatStringsSep sep (fieldsOf i)) orderedItems + "\n"
  );

  # Home trees keep their journal next to the other per-user state, system
  # trees next to the other machine wide state. One journal per tree.
  journalDir =
    if cfg.treeType == "home" then
      "${cfg.localAppData}/nix-windows"
    else
      "${cfg.programData}/nix-windows";

  deploy = pkgs.writeShellApplication {
    name = "nix-windows";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.gawk
      pkgs.jq
    ];
    text = ''
      # Exported because script resources run child processes that may want to
      # know where the Windows home directory is.
      export NIX_WINDOWS_DATA=${escapeShellArg "${dataFile}"}
      export NIX_WINDOWS_HOME=${escapeShellArg (
        if cfg.home.directory == null then "" else cfg.home.directory
      )}
      export NIX_WINDOWS_JOURNAL_DIR=${escapeShellArg journalDir}
      export NIX_WINDOWS_SYSTEM32=${escapeShellArg cfg.system32}
      export NIX_WINDOWS_TREE=${escapeShellArg name}
      export NIX_WINDOWS_TREE_TYPE=${escapeShellArg cfg.treeType}
      export NIX_WINDOWS_REV=${escapeShellArg flakeRev}

      # winget.exe is an app execution alias, not a file on PATH, and WSL does
      # not put the Windows PATH on offer for non-interactive shells. The alias
      # resolves when it is called by its full path (measured on 1.30.310).
      export NIX_WINDOWS_WINGET=${
        escapeShellArg (if cfg.winget.executable == null then "" else cfg.winget.executable)
      }
      export NIX_WINDOWS_WINGET_TIMEOUT=${escapeShellArg (toString cfg.winget.timeout)}
      export NIX_WINDOWS_WINGET_EXPORT=${escapeShellArg exportFile}
      export NIX_WINDOWS_WINGET_EXPORT_WIN=${escapeShellArg exportFileWindows}
      export NIX_WINDOWS_WINGET_WIN=${escapeShellArg wingetWindows}
      export NIX_WINDOWS_POWERSHELL=${escapeShellArg cfg.winget.powershell}

      ${builtins.readFile ./runner.sh}
    '';
  };
in
{
  options.system.build.deploy = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    description = ''
      The `nix-windows` command of this tree: `nix-windows plan|apply|check`.

      It is the only build output of a tree. Nothing here runs at activation
      time, because the Windows side must not be written by `nixos-rebuild
      switch`: activation runs as root, and files written to the Windows home
      directory by root end up owned by Administrators.
    '';
  };

  config = {
    system.build.deploy = deploy;
  };
}
