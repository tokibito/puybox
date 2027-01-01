# puybox

A container tool for Linux, written only in Object Pascal ([Puy](https://github.com/puy-lang/puy)). Without Docker, it pulls images
from Docker Hub, builds them from a `Dockerfile`, and runs the containers of a `compose.yaml`.

It was made to find out how practical Puy is. The [report](docs/reports/REPORT.md) (in Japanese) has the results.

> [!WARNING]
> **Do not use it to isolate images you do not trust.** Capabilities and `/proc` are limited, but root in a container is the same
> user as root on the host, and there is no seccomp. Run only images you trust, in a disposable virtual machine.

## Installation

On Linux (x86_64 or arm64):

```
curl -fsSL https://raw.githubusercontent.com/tokibito/puybox/main/install.sh | sudo sh
```

puybox has to run as root and needs the following (tried on Ubuntu 24.04):

- cgroup v2 with the memory controller, overlayfs and nftables
- the commands `ip` (iproute2) and `nft` (nftables): `sudo apt-get install iproute2 nftables`. `pull` does without them, and so do
  `run` and `build` with `--network host` or `none`

About the script:

- [install.sh](install.sh) checks the hash of the download and puts the program in `/usr/local/bin`, where `sudo` finds it. Run it
  again to update.
- Without `sudo`, the program goes to `~/.local/bin`. `sudo` usually does not look there, so name the whole path:
  `sudo ~/.local/bin/puybox`.
- If the folder is not in `PATH`, the script asks whether to add it to the profile of your shell, such as `~/.bashrc`.
- `PUYBOX_VERSION` (such as `0.3.0`) and `PUYBOX_INSTALL_DIR` choose another version or folder. Set them after `sudo`:
  `curl ... | sudo PUYBOX_VERSION=0.3.0 sh`.
- For scripts and CI, `PUYBOX_SILENT=1` asks nothing, shows only errors, and adds the folder to `PATH`. With `PUYBOX_ADD_TO_PATH=0` it
  leaves `PATH` alone.
- It works for version 0.3.0 and later. For an older one, take the zip file from the
  [releases](https://github.com/tokibito/puybox/releases).

### From Windows or macOS

puybox itself runs only in Linux, for example in a VM of [puyvisor](https://github.com/tokibito/puyvisor). In the VM, use the command
above. If you would rather bring the program from your computer, get it into the current folder like this. In PowerShell:

```
irm https://raw.githubusercontent.com/tokibito/puybox/main/install.ps1 | iex
```

On macOS:

```
curl -fsSL https://raw.githubusercontent.com/tokibito/puybox/main/install.sh | sh
```

Then copy the file `puybox` to the VM and run `sudo install puybox /usr/local/bin/puybox` there. In PowerShell, the program is for the
processor of your computer unless `$env:PUYBOX_ARCH` is `x64` or `arm64`.

## Usage

```
puybox pull IMAGE
puybox images
puybox run [--network bridge|host|none] [--cap-add NAME] [--cap-drop NAME] IMAGE [COMMAND [ARGUMENT...]]
puybox build [-t NAME] [OPTION...] DIRECTORY   # build --help shows the options
```

In a directory with a `compose.yaml`:

```
puybox up                   # start; Ctrl+C stops everything
puybox up -d                # return after the start; the project goes on in the background
puybox ps [--json]          # the state of the services, with health and restarts; --json is for programs
puybox logs [-f] [--tail N] [SERVICE...]
puybox exec SERVICE COMMAND [ARGUMENT...]
puybox down [--volumes]     # clean up; --volumes deletes the named volumes, too
```

`demo/compose.yaml` is an example with nginx and Valkey, and `demo/build` one that builds its image.

- When Docker runs on the same host, its firewall drops what the containers send to other computers. puybox tells you so. `run` and
  `build` can reach the network with `--network host`.
- Images and volumes are in `/var/lib/puybox` (`PUYBOX_ROOT` changes that), and the state of what runs in `/run/puybox`. The images
  stay after `down --volumes`.

## compose.yaml

puybox uses the first it finds of `compose.yaml`, `compose.yml` and `compose.json`. YAML may have anchors, aliases and merges with
`<<`.

These items work: `image`, `build` (`context`, `dockerfile`, `target`, `args`, `network`), `command`, `environment`, `volumes` (named
ones, and folders or files of the host), `ports`, `depends_on` (with `condition`, too), `healthcheck`, `restart`, `mem_limit`,
`cap_add`, `cap_drop` and `security_opt` (only `no-new-privileges`). For any other item, puybox stops and names it with its line.

A service with `build` is built at every `up`. When nothing has changed, the cache makes that fast.

### Volumes

A volume is `SOURCE:ABSOLUTE_PATH_IN_THE_CONTAINER[:ro|:rw]`. A source that starts with `.`, `/` or `~` is a folder or file of the
host.

```yaml
volumes:
  - ./src:/app                                # seen from the directory of the compose.yaml
  - ./nginx.conf:/etc/nginx/nginx.conf:ro
  - modules:/app/node_modules                 # a named one, which may lie in a folder
```

- What is missing on the host is made as a folder, and puybox tells you so. That also happens when the name of a file is wrong.
- The host is the computer that runs puybox. In a virtual machine, the folders are those of the machine.
- `~` is `HOME`, which is `/root` with `sudo puybox` on many systems.
- The user of the container writes to the folder directly, so files made by a container that runs as root belong to root.
- `down --volumes` does not delete folders of the host.

### `ps --json`

Every service has the same keys:

```json
{ "services": [ { "name": "web", "image": "nginx:alpine", "state": "running", "health": null, "exitCode": null,
                  "restarts": 0, "ports": [ { "address": "0.0.0.0", "hostPort": 8080, "containerPort": 80 } ] } ] }
```

- `state` is `waiting`, `running`, `restarting`, `ended`, `not started` or `dead` (puybox was killed).
- `health` is `starting`, `healthy` or `unhealthy` while a container with a health check runs, and otherwise `null`.
- `exitCode` is `null` unless `state` is `ended`.

## Dockerfile

- These instructions work: `FROM` (also multi-stage and `scratch`), `ARG`, `ENV`, `RUN`, `COPY` (`--from`, `--chown`, `--chmod`),
  `WORKDIR`, `USER`, `CMD`, `ENTRYPOINT`, `SHELL`, `HEALTHCHECK` and `STOPSIGNAL`. `.dockerignore` is read, too.
- `EXPOSE`, `LABEL` and `MAINTAINER` are passed over. For `VOLUME`, puybox tells you that it has no effect.
- At `ADD`, `ONBUILD`, `RUN --mount`, here-documents and others, puybox stops and names the line.
- Only the puybox on the same computer can use the images. An image can have up to 100 layers.

## Development

```
curl -fsSL https://github.com/puy-lang/puy/releases/download/v0.4.0/install.sh | PUY_VERSION=0.4.0 sh
export PATH="$HOME/.puy/bin:$PATH"
puy build && puy test -j 1
tests/install.sh                     # install.sh, with a made-up release
powershell -File tests/install.ps1   # the same for install.ps1, on Windows
```

- `puy test` runs real images and looks for mounts, links and the like that are left. Run it as root in a disposable virtual
  machine. It needs `-j 1`, because it uses port 8080 and compares the state before and after. It also uses findmnt, ip, nft, ps and
  others.
- Each pull request is tested by `.github/workflows/test.yml`, unless it changes only documents. To test a branch without one, start
  "Test" by hand on GitHub Actions.
- When a release is published on GitHub, `.github/workflows/release.yml` runs the tests and attaches the archives for linux-x64 and
  linux-arm64, and `SHA256SUMS`. The installers fail until that is done.
- The programs of a release are compressed with `--compress`, and unpack themselves into memory (memfd) at each start. On a host that
  forbids to run programs from there (`vm.memfd_noexec=2`), use one made with `puy build`, which is not compressed.

The other documents are in Japanese:

| Document | Contents |
| --- | --- |
| [REPORT.md](docs/reports/REPORT.md) | What works, an assessment of Puy, and the APIs it lacks |
| [FRICTION.md](docs/reports/FRICTION.md) | Bugs, gaps and rough edges of Puy, with code to reproduce them |
| [DECISIONS.md](docs/reports/DECISIONS.md) | Decisions and their reasons |
| [PROGRESS.md](docs/reports/PROGRESS.md) | How long the work took |
| [LATER.md](docs/LATER.md) | What has been put off |

## License

[MIT](LICENSE)
