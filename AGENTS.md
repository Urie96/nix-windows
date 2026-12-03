# nix-windows

Declarative management of the Windows side of a WSL2 machine: files under
`%USERPROFILE%`, per-user fonts, registry values, and the few installers that
have no read-back.

Two scopes, one command:

- `windowsHomeConfigurations."<windows user>@<host>"` — HKCU, per user, needs no
  administrator rights.
- `windowsConfigurations.<name>` — HKLM, machine wide. Evaluates today, carries
  no resources yet (see "System trees" below).

A tree builds exactly one derivation: `config.system.build.deploy`, a shell
script named `nix-windows` with three modes on one read-back implementation:

```bash
nix run <tree> -- plan     # print what differs; writes nothing; exits 0
nix run <tree> -- apply    # write the differences, then record them
nix run <tree> -- check    # exit 1 on drift (--allow-unknown tolerates unknowns)
```

Exit codes: `0` up to date, `1` drift or a failed apply, `2` usage or
environment error.

Options live at the top level of the `windows` class — there is no `windows.`
prefix inside a tree: `user`, `home.drive`, `home.directory`, `home.file`,
`fonts.files`, `registry`, `winget.packages`, `wsl.config`, `homeManager`,
`programs.herdr-app`.

## Working rules

- Run `plan` and `check` freely. Leave `apply` to the human: it writes to
  another operating system.
- Never run the script as root. Windows-side files written by root end up owned
  by `Administrators`, and every later user-scope run then fails.
- This repository is locked when consumed. After any change here, the consumer
  needs `nix flake update nix-windows`; `path:` and `git+file:` inputs both stay
  pinned, silently, until then.

Verify a change with:

```bash
nix build .#checks.x86_64-linux.default                # demo tree: all kinds
nix build .#checks.x86_64-linux.empty-home             # empty home tree still builds
nix build .#checks.x86_64-linux.empty-system           # empty system tree still builds
nix build .#checks.x86_64-linux.home-manager-mapping   # the Home Manager mapping
nix build .#checks.x86_64-linux.home-manager-tree      # ... and through the options
```

Checks only build the deploy script; nothing is applied. `writeShellApplication`
runs shellcheck, so a broken runner fragment fails the build.

## Layout

| path | role |
| --- | --- |
| `lib/default.nix` | `mkWindowsHome` / `mkWindows`: `evalModules` with `class = "windows"` |
| `lib/home-manager.nix` | the Home Manager mapping: one configuration in, `home.file` entries out |
| `modules/options.nix` | tree identity (`user`, `home.drive`, `home.directory`, `system32`), the resource item type, the batch option |
| `modules/activation.nix` | batch ordering, resource serialisation, the `deploy` derivation |
| `modules/runner.sh` | the script itself: modes, read-back, apply, journal |
| `modules/files.nix` | `home.file.<relative path>` |
| `modules/registry.nix` | `registry.<key>.<value name>` |
| `modules/fonts.nix` | `fonts.files` → per-user font install |
| `modules/winget.nix` | `winget.packages.<id>` → `winget install`, scope opt-in |
| `modules/wslconfig.nix` | `wsl.config` → `%USERPROFILE%\.wslconfig`, rendered as INI with CRLF |
| `modules/home-manager.nix` | `homeManager.*`: reuse Home Manager modules as `file` resources |
| `modules/programs/herdr-app.nix` | `programs.herdr-app.*`: upstream installer + settings/themes/keys |

## The model

A **resource** is data, not shell: `kind` + `key` (its identity, also used in the
journal) + the fields of that kind. Modules produce batches of resources with
`after` / `before` ordering between batches; `activation.nix` topologically
sorts them and writes the flattened list to a data file. The runner reads that
file and implements the semantics of each kind exactly once:

- `file` — in place when `cmp` compares equal to its store path. Its optional
  `onChange` hook runs only during `apply`, and only when the write actually
  happened: a file already in place has nothing to react to, so `plan` and
  `check` ignore the hook and a failing one is not retried by the next apply.
  It is for the half of a change that is not a file — restarting the program
  that reads it.
- `registry` — in place when `reg query` reports the same type and value. The
  comparison is positional, so a localized Windows build still works.
- `script` — in place when its `probe` exits 0. No probe means "cannot be read
  back": `plan` prints `?`, `check` fails unless `--allow-unknown`.
- `winget` — in place when the package id appears in `winget export`'s JSON.
  Not `winget list`: `list --id X --exact` exits 0 whether or not the package
  is installed (measured on 1.30.310) and its output is localized. The export
  runs once per invocation, not once per package, and is written to a Windows
  path, so `activation.nix` names the temporary file twice — once for WSL,
  once for `winget`. It carries the installed version, which nothing uses yet.
  `winget_forget` clears the parsed copy with `WINGET_VERSION=()`: on bash 5.3
  `unset 'WINGET_VERSION[@]'` is a silent no-op, so the copy would only grow and
  every uninstall in the same run would read back as still installed.

Scope note: no `--scope` is passed unless a package declares one. `null` (the
default) leaves the hive to the package's own installer, which raises its own
UAC prompt if it needs administrator rights; `scope = "user"` passes
`--scope user`; `scope = "machine"` passes `--scope machine` and additionally
makes `apply` start exactly that package through PowerShell's `Start-Process
-Verb RunAs` — one UAC prompt per machine wide package, answered on the Windows
desktop. `plan` and `check` never elevate, and the `winget export` read-back
runs unelevated like any other.

`--scope` is a requirement to winget, not a preference: only installers whose
manifest declares that same scope stay applicable, and a manifest that declares
none at all (`wez.wezterm`, many `inno`/`exe` packages) matches neither value
and fails with `0x8A150010 NO_APPLICABLE_INSTALLER`, whose low byte is the `16`
bash reports. That is why omitting it is the default rather than a choice per
package: it is the only value that cannot make a package uninstallable.

The read-back cannot tell the scopes apart (the export lists packages, not
scopes), so a package already installed for the user satisfies a machine wide
requirement, and nothing verifies that an install actually landed in the hive
`scope` asked for. A package recorded as machine wide is uninstalled with
`--scope machine` and re-applies the elevation; anything else — user scope, or
no scope at all — passes no `--scope`, so a package winget attributes to
neither scope is still found. Ids and source names are kept to
`[A-Za-z0-9._+@-]` at evaluation time: a machine wide install crosses the
PowerShell boundary as one command line, so an id with a space or a quote would
not survive it.

A removal is judged like an install: the exit code is logged and the read-back
decides, so an uninstaller that returns non-zero after it has already done the
work counts as removed instead of being retried on every apply. When the export
still lists the package afterwards, the failure message carries the exit code,
and one of those codes is spelled out: `0x800401F5` means winget found the
Add/Remove Programs entry but could not start the uninstaller it names — which
is what a leftover key for a program whose files are already gone looks like.
That case cannot converge on its own; the leftover key has to be deleted by
hand (`reg delete
"HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\<name>"
/f`, elevated), after which the export stops listing it and the next apply
records a journal without it.

`--no-upgrade` means a package that updates itself is left alone. Declaring
`source` is optional but makes `plan` and `check` about ten times faster:
`winget export` takes one `--source`, so a tree whose packages all name the
same one exports only that source; a tree that leaves it unset exports every
configured source.

Fields are separated by `0x1f`, not tabs: bash treats a tab in `IFS` as
whitespace and collapses runs of it, which would eat the empty fields (a script
resource without a probe, for instance). Fields may not contain the separator or
a newline; `activation.nix` rejects those at evaluation time.

A file source that is a plain path (rather than a derivation) is passed through
`builtins.path`, so it becomes a real dependency and an unreadable source fails
at evaluation time instead of at `plan` time.

`wsl.config` is sugar over `file`: it renders `%USERPROFILE%\.wslconfig` itself
rather than going through a generic INI generator, because WSL's parser takes
values unquoted and unescaped, splits a few of them on commas, and expects the
lowercase `true`/`false`. It writes CRLF and a trailing newline so taking over
an existing, hand-written file does not show up as drift. Setting
`home.file.".wslconfig"` overrides the rendered text.

### Home Manager as a generator

`homeManager.modules` reuses Home Manager modules to produce files. Home Manager
is evaluated **once per tree**, in its own module system, and whatever lands in
its `home.file` — `xdg.configFile` and friends are merged into it — becomes an
ordinary `file` resource:

```nix
homeManager = {
  modules = [ self.homeModules.wezterm ];   # deferred modules, evaluated once
  exclude = [ ".config/fish" ];             # path prefixes not to take
  include = [ ];                            # ... and holes punched in them
  moves = [ { from = ".local/share"; to = "AppData/Local"; } ];
  stateVersion = "26.05";                   # Home Manager's own, required
  extraSpecialArgs = { inherit self; };     # for modules reused on both sides
};
```

Nothing else from Home Manager is used: `home.packages` is never built,
`home.activation` never runs, `home.sessionVariables` is dropped. A `home.file`
entry arriving this way is *the same resource kind* as one declared by hand, so
`plan` / `check` / `apply`, the journal and the deletion of stale files work
without a single line of runner code knowing that Home Manager exists.

Everything is taken unless it is excluded. An allow-list was tried first and
rejected: it is a global switch, so the first module to declare one silently
changes the meaning for every other module — their files leave the desired set
and the next `apply` deletes them. Two exclusion lists, on the other hand,
merge across modules without a module order deciding the outcome.

Matching is on whole path segments, so `.config/git` covers
`.config/git/config` but not `.config/gitlab`, and a path naming a file covers
that file only. `include` wins over `exclude`: that is the only order that can
express "everything below a directory except this one file", and it is how a
hole gets punched in the defaults. `exclude` starts with what Home Manager emits
for *every* configuration and no module asked for — `.cache`, `.local/share`,
`.local/state`, `.config/environment.d`, `.config/systemd` — declared in
`modules/home-manager.nix`'s `config` section and not as the option's default,
so a module adding an exclusion of its own extends the list instead of replacing
it.

An `exclude` that matches nothing is only reported (`homeManager.stale-excludes`);
an `include` or a `moves` entry that matches nothing is an evaluation error,
because those say "this file has to exist" and silently getting nothing is the
failure worth catching. `homeManager.files` reports what happened to every entry
Home Manager generated (`in`, `in, moved to <path>`, `excluded by <rule>`), and
is the thing to `nix eval` when a program on the Windows side cannot find the
file a reused module was supposed to write.

Deliberate limits:

- Single files only. `recursive = true` (a directory) is rejected at evaluation
  time: `cmp` compares files. Exclude the path, or teach the runner a directory
  kind first.
- A path outside the home directory is rejected; there is no Windows counterpart.
- Home Manager is evaluated for a Linux platform, because that is the only one it
  knows. A module that has to generate different content for Windows branches on
  the `targetPlatform` special argument, which is `"windows"`, not on
  `pkgs.stdenv.hostPlatform`.
- Sources go through Home Manager's own `lib.file.sourceStorePath`, so a file
  Home Manager would have linked into a WSL home directory and the copy written
  to `%USERPROFILE%` are the same store path. Switching a file between
  `home.file` and `homeManager.modules`, in either direction, is not a change
  `cmp` can see; both use the `file:<relative path>` key for the same reason.

The instance is passed in, exactly like `pkgs`:

```nix
mkWindowsHome {
  ...
  homeManager = inputs.home-manager;
}
```

This repository does not depend on Home Manager, so the consumer decides which
one is evaluated, and has to keep it on the same nixpkgs as the tree's `pkgs`
(`inputs.home-manager.inputs.nixpkgs.follows = "nixpkgs"`, which a consumer that
already runs Home Manager has anyway). Importing either here would drag a second
nixpkgs into the evaluation and give every generated file a different store
path. `lib.homeManagerFiles` and
`lib.mkHomeManagerConfiguration` are exported for a module that wants to map one
configuration itself instead of going through the tree options.

### The journal

`%LOCALAPPDATA%\nix-windows\journal.tsv` (system trees:
`%ProgramData%\nix-windows\`) records what this tree wrote, as a copy of the data
file plus a header. It is written only after a fully successful `apply`, and it
keeps no history.

It exists for one comparison: `plan` and `check` diff **desired** (this
repository) against **recorded** (journal) against **actual** (read-back). The
third column is what makes deletion possible — a resource that disappears from
the configuration is removed only when the journal proves it was ours. Without
it, apply could only ever add and update, and a stale font, registry value or
installed package would live forever.

## Adding a resource kind

1. `modules/options.nix`: add the kind to the `kind` enum and the fields it
   needs.
2. `modules/activation.nix`: extend `fieldsOf` — one line per resource, seven
   fields, empty padded.
3. `modules/runner.sh`: add the `state_of`, `apply_item` and (if it can be
   removed) `obsolete_present` / `remove_entry` branches.
4. `flake.nix`: cover it in the demo tree, then `nix build
   .#checks.x86_64-linux.default`.

## System trees

`mkWindows` evaluates and builds, but no module contributes HKLM resources yet.
Writing them needs the design the empty tree deliberately leaves open: stage the
generated script into `%ProgramFiles%\nix-windows`, re-apply the ACL each run
(`Administrators` and `SYSTEM` writable), and start it once with
`Start-Process -Verb RunAs`, invoked through `cmd.exe /d` with an absolute path
(the elevated process inherits no `PATH` and reads `\\wsl.localhost` poorly).
Scope mismatches are rejected at evaluation time: an `HKLM` key in a home tree
(or the reverse) names the output it belongs to.

## Prior art

Three repositories were read while designing this one, and are the first place to
look when adding a feature. Nothing is vendored from them; they are references,
not dependencies. Check them before inventing a shape — and check what they do
differently, because each made a different call on the same questions.

| repository | shape | look at it for |
| --- | --- | --- |
| [yoshintame/nix-win](https://github.com/yoshintame/nix-win) | NixOS module inside NixOS-WSL; renders native `.cmd` / `.ps1` and applies with `windows-rebuild switch\|check` | elevation and staging (`module/rebuild/`), read-back compared with `compare.awk`, registry across other users' loaded hives, services, firewall, capabilities, power, scheduled tasks, winget with signature checks, typed `defaults.*` tweaks over raw registry, threat model |
| [calebstewart/winpkgs](https://github.com/calebstewart/winpkgs) | `windowsConfigurations` + `windowsHomeConfigurations` in the nix-darwin shape; the closure carries a PowerShell runtime | generations, rollback and GC (`runtime/`), home-manager modules reused under a cross `pkgs`, nixpkgs↔winget id overlay, fonts from Nix packages, optional features, local groups, installer that needs no WSL, `DESIGN.md` |
| [anko9801/nix-windows](https://github.com/anko9801/nix-windows) | `lib.mkNixWindows` on `evalModules`, closest to this repository's layout | typed per-program modules (`modules/`), `windows.file` with content hashes and stale-file cleanup, `lib/dag.nix` ordering, assertions, scoop and winget |

Each remains a live source of option names and of Windows-side argument
handling; read the code, not only the README, when the question is how a
particular `reg` / `sc` / `winget` / ACL call is spelled. Divergence is
intentional in at least two places: they apply with a PowerShell runtime and
keep generations, while this repository serialises resources to a data file and
reads them with one bash implementation — and only this repository keeps a
journal to decide what may be deleted.

## Consuming this flake

```nix
flake.windowsHomeConfigurations."alice@wsl" =
  inputs.nix-windows.lib.mkWindowsHome {
    name = "alice@wsl";                       # identity: user and %USERPROFILE% derive from it
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;   # passed in, never imported here
    flakeRev = self.rev or self.dirtyRev or "unknown";
    modules = [ self.windowsModules.font ];   # class = "windows"
    homeManager = inputs.home-manager;        # only when the tree uses homeManager.modules
  };
```

`pkgs` is a parameter on purpose: importing nixpkgs here would give the font
package a second store path, so `cmp` would never match and every apply would
rewrite the same bytes. The consumer must also set
`inputs.nix-windows.inputs.nixpkgs.follows = "nixpkgs"`, and the Home Manager it
passes has to be on that same nixpkgs
(`inputs.home-manager.inputs.nixpkgs.follows = "nixpkgs"`).

Prose, comments, identifiers, commit messages and output text in this repository
are English.
