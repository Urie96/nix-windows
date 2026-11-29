# nix-windows

Declarative management of the Windows side of a WSL2 machine: files under
`%USERPROFILE%`, per-user fonts, registry values, winget packages, installers.

```bash
nix run .#checks.x86_64-linux.default -- plan
```

See [AGENTS.md](AGENTS.md) for the model, the working rules and how another
flake consumes this one.
