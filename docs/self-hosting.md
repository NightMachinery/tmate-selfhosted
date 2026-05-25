# Self-hosting tmate-ssh-server

This checkout self-hosts `tmate-ssh-server` directly on the host, without
Docker. The process runs in tmux and Caddy serves a small intranet-friendly
HTTP page with the client configuration.

## Requirements

Install the native build/runtime dependencies first:

```sh
sudo apt-get update
sudo apt-get install -y \
  autoconf automake build-essential pkg-config tmux caddy \
  libevent-dev libmsgpack-dev libncurses-dev libssh-dev libssl-dev zlib1g-dev
```

The script also uses `ssh-keygen` and `ss`, normally provided by
`openssh-client` and `iproute2`.

On this host, apt is expected to use an Iranian Ubuntu mirror directly, without
proxy variables. The current setup uses `http://ir.archive.ubuntu.com/ubuntu`
for the normal and security suites. A backup of the previous source file was
left at `/etc/apt/sources.list.d/ubuntu.sources.bak-tmate`.

## Configuration

Defaults:

```sh
URL=https://tmate.pinky.lilf.ir
SSH_HOSTNAME=tmate.pinky.lilf.ir
SSH_PORT_LISTEN=2200
SSH_PORT_ADVERTISE=2200
BIND_ADDR=0.0.0.0
```

Override values inline when needed:

```sh
URL=https://tmate.example.lan SSH_PORT_LISTEN=2222 ./self_host.zsh setup
```

`SSH_PORT_LISTEN` must be reachable directly by tmate clients. Caddy serves the
HTTPS configuration/install page and redirects HTTP to HTTPS; it does not proxy
SSH.

Proxy environment variables are passed through to tmux sessions when already
present in the shell. They are not hardcoded into `self_host.zsh`.

`setup` and `redeploy` refresh a local client install mirror under
`.self_host/www/packages` when apt is available on the server. Apt package
downloads intentionally run without proxy variables and use the configured
Iranian Ubuntu mirror. `start` does not contact apt; it only serves whatever is
already mirrored, so it can run during an internet blackout.

## Commands

```sh
./self_host.zsh setup       # stop, build, generate keys, configure Caddy, start
./self_host.zsh start       # stop normal/dev sessions, then start
./self_host.zsh stop        # stop normal/dev sessions
./self_host.zsh redeploy    # stop, rebuild latest local source, start
./self_host.zsh dev-start   # rebuild/restart on source changes if inotifywait exists
```

`dev-start` runs in a separate tmux session and uses `inotifywait` when
available. Without it, it builds and runs once with verbose logging.

## Client setup

After `setup`, open the configured URL and run the local installer:

```sh
curl -fsSL https://tmate.pinky.lilf.ir/install.sh | sh
```

The installer creates `~/.tmate.conf` if it does not already exist, then installs
`tmate` only from this server. It does not call Homebrew, apt, dnf, yum, pacman,
apk, pkg, or any other external package manager on the client.

Currently mirrored by `setup`/`redeploy`:

- Official static Linux release tarballs for amd64, arm64, i386, armv7, and
  armv6.
- Debian/Ubuntu amd64 `.deb` files for `tmate` and its non-libc runtime
  dependencies, kept as a fallback.

The installer also supports local tarball artifacts if they are added to
`.self_host/www/packages`:

- `tmate-darwin-arm64.tar.gz`
- `tmate-darwin-amd64.tar.gz`

Each tarball must contain an executable file named `tmate`. A single static
binary is copied to `~/.local/bin/tmate`. A bundle layout is also supported:

```text
bin/tmate
lib/*.dylib
```

Bundle tarballs are copied to `~/.local/opt/tmate`, and the installer creates
`~/.local/bin/tmate` as a symlink to `~/.local/opt/tmate/bin/tmate`. For macOS,
build the binary so its non-system dynamic libraries resolve relative to the
bundle, for example with install names/rpaths based on `@loader_path/../lib`.

The generated `.tmate.conf` looks like:

```tmux
set -g tmate-server-host tmate.pinky.lilf.ir
set -g tmate-server-port 2200
set -g tmate-server-rsa-fingerprint SHA256:...
set -g tmate-server-ed25519-fingerprint SHA256:...
```

Put those lines in the client machine's `~/.tmate.conf`.

## Caddy

`self_host.zsh` manages this block in `~/Caddyfile`:

```caddy
# BEGIN tmate self-host
http://tmate.pinky.lilf.ir {
	redir https://tmate.pinky.lilf.ir{uri} permanent
}

https://tmate.pinky.lilf.ir {
	encode zstd gzip
	root * /home/ubuntu/base/tmate/.self_host/www
	file_server
}
# END tmate self-host
```

The page is plain local HTML with no external assets and an HTTP-compatible
copy button fallback.
