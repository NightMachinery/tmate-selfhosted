#!/usr/bin/env zsh
set -euo pipefail

APP_NAME=${APP_NAME:-tmate}
ROOT_DIR=${0:A:h}
SELF_HOST_DIR=${SELF_HOST_DIR:-$ROOT_DIR/.self_host}
PREFIX_DIR=${PREFIX_DIR:-$SELF_HOST_DIR/prefix}
BIN_PATH=${BIN_PATH:-$PREFIX_DIR/bin/tmate-ssh-server}
KEYS_DIR=${KEYS_DIR:-$SELF_HOST_DIR/keys}
WWW_DIR=${WWW_DIR:-$SELF_HOST_DIR/www}
LOG_DIR=${LOG_DIR:-$SELF_HOST_DIR/logs}
CADDYFILE=${CADDYFILE:-$HOME/Caddyfile}
URL=${URL:-https://${APP_NAME}.pinky.lilf.ir}
SITE_HOST=${${URL#http://}#https://}
SITE_HOST=${SITE_HOST%%/*}
HTTPS_URL=https://$SITE_HOST
HTTP_URL=http://$SITE_HOST
SSH_HOSTNAME=${SSH_HOSTNAME:-$SITE_HOST}
SSH_PORT_LISTEN=${SSH_PORT_LISTEN:-2200}
SSH_PORT_ADVERTISE=${SSH_PORT_ADVERTISE:-$SSH_PORT_LISTEN}
BIND_ADDR=${BIND_ADDR:-0.0.0.0}
SESSION=${SESSION:-${APP_NAME}-ssh-server}
DEV_SESSION=${DEV_SESSION:-${APP_NAME}-ssh-server-dev}

tmuxnew () {
	tmux kill-session -t "$1" &> /dev/null || true
	tmux new -d -s "$@"
}

log() {
	print -r -- "[$APP_NAME] $*"
}

die() {
	print -r -- "[$APP_NAME] error: $*" >&2
	exit 1
}

require_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

port_in_use() {
	local port="$1"
	ss -H -ltn "( sport = :$port )" 2>/dev/null | grep -q .
}

check_port_free() {
	local port="$1"
	if port_in_use "$port"; then
		die "TCP port $port is already in use; set SSH_PORT_LISTEN to a free port"
	fi
}

ensure_tools() {
	require_cmd tmux
	require_cmd ssh-keygen
	require_cmd ss
}

ensure_build_tools() {
	require_cmd autoconf
	require_cmd automake
	require_cmd aclocal
	require_cmd autoreconf
	require_cmd gcc
	require_cmd make
	require_cmd pkg-config
}

ensure_keys() {
	mkdir -p "$KEYS_DIR"
	[[ -f "$KEYS_DIR/ssh_host_rsa_key" ]] || ssh-keygen -t rsa -b 4096 -f "$KEYS_DIR/ssh_host_rsa_key" -N ''
	[[ -f "$KEYS_DIR/ssh_host_ed25519_key" ]] || ssh-keygen -t ed25519 -f "$KEYS_DIR/ssh_host_ed25519_key" -N ''
}

fingerprint() {
	ssh-keygen -l -E SHA256 -f "$1.pub" | awk '{print $2}'
}

client_config() {
	cat <<EOF
set -g tmate-server-host $SSH_HOSTNAME
set -g tmate-server-port $SSH_PORT_ADVERTISE
set -g tmate-server-rsa-fingerprint $(fingerprint "$KEYS_DIR/ssh_host_rsa_key")
set -g tmate-server-ed25519-fingerprint $(fingerprint "$KEYS_DIR/ssh_host_ed25519_key")
EOF
}

build_server() {
	ensure_build_tools
	mkdir -p "$PREFIX_DIR" "$LOG_DIR"
	cd "$ROOT_DIR"
	[[ -x ./configure ]] || ./autogen.sh
	./configure --prefix="$PREFIX_DIR" CFLAGS="-D_GNU_SOURCE"
	make -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || print 2)"
	make install
}

mirror_client_packages() {
	local packages_dir="$WWW_DIR/packages"
	mkdir -p "$packages_dir"
	if command -v curl >/dev/null 2>&1; then
		(
			cd "$packages_dir"
			local asset base
			base=https://github.com/tmate-io/tmate/releases/download/2.4.0
			for asset in \
				tmate-2.4.0-static-linux-amd64.tar.xz \
				tmate-2.4.0-static-linux-arm64v8.tar.xz \
				tmate-2.4.0-static-linux-i386.tar.xz \
				tmate-2.4.0-static-linux-arm32v7.tar.xz \
				tmate-2.4.0-static-linux-arm32v6.tar.xz; do
				curl -fL -C - --retry 20 --retry-all-errors --retry-delay 2 --connect-timeout 10 --max-time 900 -o "$asset" "$base/$asset" || true
			done
		)
	fi
	if command -v apt-get >/dev/null 2>&1; then
		(
			cd "$packages_dir"
			env -u ALL_PROXY -u all_proxy -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
				-u npm_config_proxy -u npm_config_https_proxy \
				apt-get download tmate libevent-2.1-7t64 libmsgpackc2 libssh-4 libtinfo6 >/dev/null 2>&1 || true
		)
	fi
	write_package_index
}

write_package_index() {
	local packages_dir="$WWW_DIR/packages"
	local file name
	mkdir -p "$packages_dir"
	: > "$packages_dir/packages.txt.tmp"
	for file in "$packages_dir"/*(.N); do
		name=${file:t}
		case "$name" in
			*.deb) print -r -- "$name" >> "$packages_dir/packages.txt.tmp" ;;
			*.tar.gz) tar -tzf "$file" >/dev/null 2>&1 && print -r -- "$name" >> "$packages_dir/packages.txt.tmp" ;;
			*.tar.xz) tar -tJf "$file" >/dev/null 2>&1 && print -r -- "$name" >> "$packages_dir/packages.txt.tmp" ;;
		esac
	done
	sort -o "$packages_dir/packages.txt" "$packages_dir/packages.txt.tmp"
	rm -f "$packages_dir/packages.txt.tmp"
}

write_install_script() {
	local rsa_fp ed_fp
	rsa_fp=$(fingerprint "$KEYS_DIR/ssh_host_rsa_key")
	ed_fp=$(fingerprint "$KEYS_DIR/ssh_host_ed25519_key")
	cat > "$WWW_DIR/install.sh" <<EOF
#!/bin/sh
set -eu

BASE_URL=\${BASE_URL:-$HTTPS_URL}
TMATE_CONF=\${TMATE_CONF:-"\$HOME/.tmate.conf"}

write_config() {
	mkdir -p "\$(dirname "\$TMATE_CONF")"
	if [ ! -e "\$TMATE_CONF" ]; then
		cat > "\$TMATE_CONF" <<'CONFIG'
set -g tmate-server-host $SSH_HOSTNAME
set -g tmate-server-port $SSH_PORT_ADVERTISE
set -g tmate-server-rsa-fingerprint $rsa_fp
set -g tmate-server-ed25519-fingerprint $ed_fp
CONFIG
		echo "created \$TMATE_CONF"
	else
		echo "\$TMATE_CONF already exists; leaving it unchanged"
	fi
}

have() {
	command -v "\$1" >/dev/null 2>&1
}

sudo_cmd() {
	if [ "\$(id -u)" -eq 0 ]; then
		printf ''
	elif have sudo; then
		printf 'sudo'
	else
		printf ''
	fi
}

install_debian_mirror() {
	tmp=\$(mktemp -d)
	trap 'rm -rf "\$tmp"' EXIT INT TERM
	curl -fsSL "\$BASE_URL/packages/packages.txt" -o "\$tmp/packages.txt" || return 1
	grep -q '^tmate_.*_amd64\\.deb\$' "\$tmp/packages.txt" || return 1
	while IFS= read -r pkg; do
		[ -n "\$pkg" ] || continue
		case "\$pkg" in
			*.deb) ;;
			*) continue ;;
		esac
		curl -fsSL "\$BASE_URL/packages/\$pkg" -o "\$tmp/\$pkg" || return 1
	done < "\$tmp/packages.txt"
	SUDO_CMD=\$(sudo_cmd)
	\$SUDO_CMD dpkg -i "\$tmp"/*.deb
}

install_tarball_mirror() {
	artifact=\$1
	tmp=\$(mktemp -d)
	trap 'rm -rf "\$tmp"' EXIT INT TERM
	curl -fsSL "\$BASE_URL/packages/packages.txt" -o "\$tmp/packages.txt" || return 1
	grep -qx "\$artifact" "\$tmp/packages.txt" || return 1
	curl -fsSL "\$BASE_URL/packages/\$artifact" -o "\$tmp/tmate-archive" || return 1
	mkdir -p "\$HOME/.local/bin"
	case "\$artifact" in
		*.tar.gz) tar -xzf "\$tmp/tmate-archive" -C "\$tmp" ;;
		*.tar.xz) tar -xJf "\$tmp/tmate-archive" -C "\$tmp" ;;
		*) echo "unsupported artifact format: \$artifact" >&2; return 1 ;;
	esac
	found=\$(find "\$tmp" -type f -name tmate -perm -u+x | head -n 1)
	[ -n "\$found" ] || {
		echo "mirrored artifact \$artifact does not contain an executable tmate file" >&2
		return 1
	}
	case "\$found" in
		*/bin/tmate)
			bundle_root=\$(dirname "\$(dirname "\$found")")
			mkdir -p "\$HOME/.local/opt"
			rm -rf "\$HOME/.local/opt/tmate"
			cp -R "\$bundle_root" "\$HOME/.local/opt/tmate"
			ln -sf "\$HOME/.local/opt/tmate/bin/tmate" "\$HOME/.local/bin/tmate"
			;;
		*)
			cp "\$found" "\$HOME/.local/bin/tmate"
			chmod +x "\$HOME/.local/bin/tmate"
			;;
	esac
	case ":\$PATH:" in
		*:"\$HOME/.local/bin":*) ;;
		*) echo "installed tmate to \$HOME/.local/bin; add it to PATH if your shell does not already include it" ;;
	esac
}

install_tmate() {
	if have tmate; then
		return 0
	fi

	os=\$(uname -s 2>/dev/null || echo unknown)
	arch=\$(uname -m 2>/dev/null || echo unknown)

	case "\$os:\$arch" in
		Linux:x86_64|Linux:amd64)
			if install_tarball_mirror tmate-2.4.0-static-linux-amd64.tar.xz; then
				return 0
			fi
			if have dpkg && install_debian_mirror; then
				return 0
			fi
			;;
		Linux:i386|Linux:i686)
			if install_tarball_mirror tmate-2.4.0-static-linux-i386.tar.xz; then
				return 0
			fi
			;;
		Darwin:arm64)
			if install_tarball_mirror tmate-darwin-arm64.tar.gz; then
				return 0
			fi
			;;
		Darwin:x86_64|Darwin:amd64)
			if install_tarball_mirror tmate-darwin-amd64.tar.gz; then
				return 0
			fi
			;;
		Linux:aarch64|Linux:arm64)
			if install_tarball_mirror tmate-2.4.0-static-linux-arm64v8.tar.xz; then
				return 0
			fi
			;;
		Linux:armv7l|Linux:armv7)
			if install_tarball_mirror tmate-2.4.0-static-linux-arm32v7.tar.xz; then
				return 0
			fi
			;;
		Linux:armv6l|Linux:armv6)
			if install_tarball_mirror tmate-2.4.0-static-linux-arm32v6.tar.xz; then
				return 0
			fi
			;;
	esac

	echo "tmate is not installed and this server has no mirrored offline package for \$os/\$arch" >&2
	echo "Add a local artifact under \$BASE_URL/packages/ and rerun this installer." >&2
	return 1
}

write_config
install_tmate
echo "tmate is ready. Start a session with: tmate"
EOF
	chmod +x "$WWW_DIR/install.sh"
}

write_www() {
	mkdir -p "$WWW_DIR"
	write_package_index
	local rsa_fp ed_fp
	rsa_fp=$(fingerprint "$KEYS_DIR/ssh_host_rsa_key")
	ed_fp=$(fingerprint "$KEYS_DIR/ssh_host_ed25519_key")
	write_install_script
	cat > "$WWW_DIR/index.html" <<EOF
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>tmate self-host</title>
  <style>
    :root { color-scheme: light dark; font-family: system-ui, sans-serif; }
    body { margin: 0; padding: 2rem; line-height: 1.5; }
    main { max-width: 820px; margin: 0 auto; }
    pre { overflow: auto; padding: 1rem; border: 1px solid #8885; border-radius: 6px; }
    button { padding: .55rem .8rem; border-radius: 6px; border: 1px solid #8888; cursor: pointer; }
  </style>
</head>
<body>
<main>
  <h1>tmate self-host</h1>
  <p>SSH endpoint: <code>$SSH_HOSTNAME:$SSH_PORT_ADVERTISE</code></p>
  <h2>Install</h2>
  <pre id="install">curl -fsSL $HTTPS_URL/install.sh | sh</pre>
  <button data-copy="install">Copy install command</button>
  <h2>.tmate.conf</h2>
  <pre id="config">set -g tmate-server-host $SSH_HOSTNAME
set -g tmate-server-port $SSH_PORT_ADVERTISE
set -g tmate-server-rsa-fingerprint $rsa_fp
set -g tmate-server-ed25519-fingerprint $ed_fp</pre>
  <button data-copy="config">Copy config</button>
</main>
<script>
document.addEventListener('click', function (event) {
  var button = event.target.closest('[data-copy]');
  if (!button) return;
  var text = document.getElementById(button.getAttribute('data-copy')).innerText;
  var label = button.textContent;
  var textarea = document.createElement('textarea');
  textarea.value = text;
  textarea.setAttribute('readonly', '');
  textarea.style.position = 'fixed';
  textarea.style.opacity = '0';
  document.body.appendChild(textarea);
  textarea.select();
  document.execCommand('copy');
  textarea.remove();
  button.textContent = 'Copied';
  setTimeout(function () { button.textContent = label; }, 1200);
});
</script>
</body>
</html>
EOF
}

write_caddyfile() {
	mkdir -p "${CADDYFILE:h}"
	touch "$CADDYFILE"
	local begin="# BEGIN ${APP_NAME} self-host"
	local end="# END ${APP_NAME} self-host"
	local tmp
	tmp=$(mktemp)
	awk -v begin="$begin" -v end="$end" '
		$0 == begin { skip = 1; next }
		$0 == end { skip = 0; next }
		!skip { print }
	' "$CADDYFILE" > "$tmp"
	cat >> "$tmp" <<EOF

$begin
$HTTP_URL {
	redir $HTTPS_URL{uri} permanent
}

$HTTPS_URL {
	encode zstd gzip
	root * $WWW_DIR
	file_server
}
$end
EOF
	mv "$tmp" "$CADDYFILE"
	if command -v caddy >/dev/null 2>&1; then
		caddy fmt --overwrite "$CADDYFILE" >/dev/null 2>&1 || true
		caddy reload --config "$CADDYFILE" >/dev/null 2>&1 || true
	fi
}

collect_tmux_env_args() {
	TMUX_ENV_ARGS=()
	local name
	for name in ALL_PROXY all_proxy http_proxy https_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY no_proxy npm_config_proxy npm_config_https_proxy; do
		if [[ -n "${(P)name:-}" ]]; then
			TMUX_ENV_ARGS+=(-e "$name=${(P)name}")
		fi
	done
}

stop() {
	tmux kill-session -t "$SESSION" &> /dev/null || true
	tmux kill-session -t "$DEV_SESSION" &> /dev/null || true
}

start() {
	ensure_tools
	stop
	[[ -x "$BIN_PATH" ]] || build_server
	ensure_keys
	check_port_free "$SSH_PORT_LISTEN"
	write_www
	write_caddyfile
	collect_tmux_env_args
	tmuxnew "$SESSION" "${TMUX_ENV_ARGS[@]}" "$BIN_PATH -b ${(q)BIND_ADDR} -p ${(q)SSH_PORT_LISTEN} -q ${(q)SSH_PORT_ADVERTISE} -k ${(q)KEYS_DIR} -h ${(q)SSH_HOSTNAME} -v 2>&1 | tee -a ${(q)LOG_DIR}/server.log"
	log "started tmux session $SESSION"
	log "web page: $HTTPS_URL"
	log "ssh endpoint: $SSH_HOSTNAME:$SSH_PORT_ADVERTISE"
}

dev_loop() {
	while true; do
		build_server
		"$BIN_PATH" -b "$BIND_ADDR" -p "$SSH_PORT_LISTEN" -q "$SSH_PORT_ADVERTISE" -k "$KEYS_DIR" -h "$SSH_HOSTNAME" -vv &
		local child=$!
		if command -v inotifywait >/dev/null 2>&1; then
			inotifywait -qr -e modify,create,delete,move --include '.*\.(c|h)$|Makefile\.am|configure\.ac' "$ROOT_DIR" || true
			kill "$child" 2>/dev/null || true
			wait "$child" 2>/dev/null || true
		else
			wait "$child"
			break
		fi
	done
}

dev_start() {
	ensure_tools
	stop
	ensure_keys
	check_port_free "$SSH_PORT_LISTEN"
	write_www
	write_caddyfile
	collect_tmux_env_args
	tmuxnew "$DEV_SESSION" "${TMUX_ENV_ARGS[@]}" "${(q)0} _dev-loop"
	log "started development tmux session $DEV_SESSION"
}

setup() {
	stop
	build_server
	ensure_keys
	mirror_client_packages
	start
	print
	log "client config:"
	client_config
}

redeploy() {
	stop
	build_server
	ensure_keys
	mirror_client_packages
	start
}

case "${1:-}" in
	setup) setup ;;
	redeploy) redeploy ;;
	start) start ;;
	stop) stop ;;
	dev-start) dev_start ;;
	_dev-loop) dev_loop ;;
	*) die "usage: $0 [setup|redeploy|start|stop|dev-start]" ;;
esac
