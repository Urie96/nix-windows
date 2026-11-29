{
  config,
  lib,
  treeType,
  ...
}:
let
  inherit (lib) mkOption types;

  cfg = config;

  sections = cfg.wsl.config;

  # `.wslconfig` is an INI file that the Windows-side `wsl.exe` reads when it
  # starts the VM: one section per feature area (`[wsl2]`, `[experimental]`,
  # `[boot]`, `[automount]`, ...), plain `key=value` lines, values unquoted and
  # never escaped. So it is rendered here instead of going through a generic
  # INI generator: a value containing `=` or `,` must stay as written, and
  # nothing may be surrounded with quotes.
  renderValue =
    v:
    if builtins.isBool v then
      (if v then "true" else "false")
    else if builtins.isList v then
      # WSL splits a few values on commas (`ignoredPorts=3000,9000`).
      lib.concatStringsSep "," (map renderValue v)
    else
      toString v;

  renderSection =
    name: values:
    "[${name}]\n"
    + lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: "${k}=${renderValue v}") values);

  # Blank line between sections and a trailing newline: that is what a
  # hand-written .wslconfig looks like, and it keeps `plan` quiet when this
  # module takes over an existing file.
  rendered = lib.concatStringsSep "\n\n" (lib.mapAttrsToList renderSection sections) + "\n";

  # A newline or a `=` in a name would silently produce a file WSL parses
  # differently from what was written here.
  badName = s: s == "" || lib.hasInfix "\n" s || lib.hasInfix "=" s || lib.hasInfix "[" s;

  invalidNames = lib.concatLists (
    lib.mapAttrsToList (
      section: values:
      lib.optional (badName section) "section [${section}]"
      ++ lib.concatLists (
        lib.mapAttrsToList (
          key: value:
          lib.optional (badName key) "${section}.<${key}>"
          ++ lib.optional (!(badName key) && lib.hasInfix "\n" (renderValue value)) "${section}.${key}"
        ) values
      )
    ) sections
  );
in
{
  options.wsl.config = mkOption {
    type = types.attrsOf (
      types.attrsOf (
        types.oneOf [
          types.bool
          types.int
          types.str
          (types.listOf (
            types.oneOf [
              types.int
              types.str
            ]
          ))
        ]
      )
    );
    default = { };
    example = lib.literalExpression ''
      {
        wsl2 = {
          networkingMode = "mirrored";
          autoProxy = false;
          ignoredPorts = [
            3000
            8080
          ];
        };
        experimental.autoMemoryReclaim = "gradual";
      }
    '';
    description = ''
      Content of `%USERPROFILE%\.wslconfig`: one attribute per section
      (`wsl2`, `experimental`, `boot`, `automount`, `interop`, ...), one
      attribute per key inside. Booleans become `true`/`false`, lists become
      comma separated values, everything else is written as-is.

      The file is written by `home.file`, so it is an ordinary `file` resource:
      `plan`/`check` compare it byte for byte, and `apply` only rewrites it when
      it differs. Setting `home.file.".wslconfig"` yourself overrides it.

      WSL reads this file on VM startup, so a change takes effect only after
      `wsl --shutdown`.
    '';
  };

  config = lib.mkIf (sections != { }) {
    home.file.".wslconfig".text = lib.mkDefault (
      if treeType != "home" then
        throw "nix-windows: wsl.config only exists in windowsHomeConfigurations; .wslconfig belongs to the Windows user profile"
      else if invalidNames != [ ] then
        throw "nix-windows: wsl.config has unusable names (no newlines, no '=' or '[' in a key): ${lib.concatStringsSep ", " invalidNames}"
      else
        # Windows' own tooling writes CRLF and the runner compares with `cmp`,
        # so match it instead of normalising the file on the first apply.
        lib.replaceStrings [ "\n" ] [ "\r\n" ] rendered
    );
  };
}
