# CLAUDE.md

puybox pulls and builds images and runs the containers of a `compose.yaml` on Linux without Docker, written in Object Pascal (Puy).
It is often used in a VM of [puyvisor](https://github.com/tokibito/puyvisor).

## Commands

Puy is fixed at 0.4.0 in `puy.toml` (see the README for installing it).

```
puy fmt                              # format; CI runs `puy fmt --check`
puy build                            # dist/linux-x64/puybox, which the tests run
puy test -j 1                        # as root, in a disposable VM with cgroup v2
puy test -j 1 --filter Model_test    # these need neither root nor a VM
tests/install.sh                     # install.sh, with a made-up release
powershell -File tests/install.ps1   # the same for install.ps1, on Windows
.github/pack.sh                      # the archives of a release, in dist/release
```

- **Run `puy build` before `puy test`.** The tests of whole commands use the built program, not the sources.
- The tests of whole commands change the network, cgroups and mounts of the computer. Do not run them on one that is in use.

## Layout

- `src/Puybox/`: the code. `App` (command line) → `Compose` (commands) → `Supervisor` (a project that runs) → `Container` →
  `Launch` (process 1 of a container). `Model` reads the compose file, `Builder` runs a `Dockerfile`.
- `tests/Puybox/`: `Support` has the helpers. `Snapshot` and `CheckSame` find what a command has left behind.
- `install.sh`, `install.ps1`: users run them straight from `main`, so a merge publishes them at once. The names in the archives
  come from `.github/pack.sh`; change them together.
- `docs/reports/`: decisions, problems of Puy, and the assessment of Puy. `docs/LATER.md`: what has been put off.

## Rules

- A release starts when it is published on GitHub. Only the owner does that.
- Call external programs only in `Host.pas`, and no others than `ip` and `nft`.
- Nothing may be left on the host after a command, also when puybox was killed: the next command cleans up.
- Never delete or replace files of the user in folders of the host that are mounted.
- For something in a compose file or a `Dockerfile` that does not work, stop and name it with its line. Do not pass over it silently.
- Raise `EPuybox` for failures that the user sees.
- Comments give only reasons that the code does not show.

## Documents

- The README, this file, code comments and messages of the program are in English. The documents in `docs/` and the descriptions of
  pull requests are in Japanese.
- Update the README when behavior changes.
- Read `docs/reports/DECISIONS.md` before changing how something works. Add new decisions at the end with the next number (`D-nn`).
- Record problems of Puy in `docs/reports/FRICTION.md` (`F-nn`) with code to reproduce them.
