#!/bin/bash
#
# Provision a bare Debian trixie host. Run as root, once, on a fresh image.
#
#   ./provision.sh                                     # interactive
#   YN_SOURCES=y YN_SWAP=y SWAP_GB=2 ./provision.sh    # non-interactive
#
# Prompts are read from /dev/tty, so piping the script into bash works too.
# Every step must succeed or the run aborts; progress goes to /var/log/provision.log.

# Requires bash: a plain `sh provision.sh` would die with a confusing
# "EUID: parameter not set" at the first bashism.
if [ -z "${BASH_VERSION:-}" ]; then
	printf 'error: this script requires bash (bash provision.sh, or pipe it into bash)\n' >&2
	exit 1
fi

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none

log() { printf '>>> %s\n' "$*"; }
die() { printf '!!! %s\n' "$*" >&2; exit 1; }

# -f: fail (instead of writing an HTML error page) on 4xx/5xx
fetch() { curl -fsSL --retry 3 --retry-delay 2 -o "$2" "$1"; }

[[ ${EUID} -eq 0 ]] || die "must run as root"

exec > >(tee -a /var/log/provision.log) 2>&1
trap 'printf "!!! failed: line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

# shellcheck disable=SC1091
. /etc/os-release
DISTRIB=${VERSION_CODENAME:?}
log "provisioning Debian $DISTRIB"

# Never stop on a conffile question in a non-interactive run.
APT=(apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

#### prompts ##################################################################

ask() { # ask VAR QUESTION DEFAULT
	local var=$1 question=$2 default=$3 answer=
	[[ -n ${!var:-} ]] && return 0
	if { exec 3</dev/tty; } 2>/dev/null; then
		printf '%s [%s]: ' "$question" "$default" >&2
		read -r answer <&3 || answer=
		exec 3<&-
	fi
	printf -v "$var" '%s' "${answer:-$default}"
}

ask YN_SOURCES "update /etc/apt/sources.list from the fastest mirror?" n
ask YN_SWAP "create a swapfile?" n
if [[ ${YN_SWAP,,} == y* ]]; then
	ask SWAP_GB "swapfile size in GiB" 1
	if [[ ! $SWAP_GB =~ ^[0-9]+$ ]] || ((SWAP_GB <= 0)); then
		die "SWAP_GB must be a positive integer, got '$SWAP_GB'"
	fi
fi

#### locale ###################################################################

sed -i -E 's/^# *en_US\.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
# PAM reads this for every session; the old /etc/profile exports only covered
# interactive login shells.
cat > /etc/default/locale <<'EOF'
LANG="en_US.UTF-8"
LC_ALL="en_US.UTF-8"
LC_MESSAGES="en_US.UTF-8"
EOF

#### apt sources ##############################################################

if [[ ${YN_SOURCES,,} == y* ]]; then
	log "rewriting apt sources (netselect-apt)"
	"${APT[@]}" update
	"${APT[@]}" install netselect-apt

	( cd "$tmpdir" && netselect-apt -n "$DISTRIB" -o sources.list )

	# netselect-apt comments the security repo out for any suite other than
	# "stable" and writes the pre-bullseye "stable/updates" path. Fix both.
	sed -i -E "s@^# deb http://security\.debian\.org/ stable-security@deb http://security.debian.org/debian-security ${DISTRIB}-security@" "$tmpdir/sources.list"
	grep -qE "^deb http://security\.debian\.org/debian-security ${DISTRIB}-security " "$tmpdir/sources.list" \
		|| die "netselect-apt produced no ${DISTRIB}-security repo"

	# Only one definition of the Debian suites may be active: bookworm+ images
	# use the deb822 file, netselect-apt generates the classic format.
	if [[ -f /etc/apt/sources.list ]]; then
		mv /etc/apt/sources.list /etc/apt/sources.list.bak
	fi
	if [[ -f /etc/apt/sources.list.d/debian.sources ]]; then
		mv /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list.d/debian.sources.bak
	fi
	install -m 0644 "$tmpdir/sources.list" /etc/apt/sources.list
fi

#### swap #####################################################################

if [[ ${YN_SWAP,,} == y* ]]; then
	if [[ ! -f /swapfile ]]; then
		log "creating ${SWAP_GB} GiB swapfile"
		dd if=/dev/zero of=/swapfile bs=1M count=$((SWAP_GB * 1024)) status=progress
		chmod 0600 /swapfile
		mkswap /swapfile
	fi
	if ! swapon --show=NAME --noheadings | grep -qx /swapfile; then
		swapon /swapfile
	fi
	grep -qE '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab \
		|| printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
	printf 'vm.swappiness = 10\n' > /etc/sysctl.d/99-swap.conf
	sysctl -q -w vm.swappiness=10
fi

#### shared memory ############################################################

# PostgreSQL has used mmap since 9.3 and ignores these, but keep them for
# anything else that still attaches SysV shared memory.
page_size=$(getconf PAGE_SIZE)
phys_pages=$(getconf _PHYS_PAGES)
shmall=$((phys_pages / 2))          # half of RAM, in pages
shmmax=$((shmall * page_size))      # ... i.e. half of RAM, in bytes
printf 'kernel.shmmax = %s\nkernel.shmall = %s\n' "$shmmax" "$shmall" \
	> /etc/sysctl.d/99-postgresql.conf
sysctl -q -p /etc/sysctl.d/99-postgresql.conf

#### packages #################################################################

log "updating package lists"
"${APT[@]}" update

log "upgrading"
"${APT[@]}" full-upgrade

log "removing apache/php"
"${APT[@]}" purge libapache2-mod-php apache2 php mysql-common
"${APT[@]}" autoremove

log "installing packages"
# postgresql-contrib no longer exists in trixie: the contrib modules ship
# inside postgresql-17.
"${APT[@]}" install \
	build-essential sudo ca-certificates curl wget git gnupg \
	nginx postgresql postgresql-client apt-dater-host \
	debian-goodies chrony supervisor redis-server fail2ban needrestart \
	python3-systemd certbot python3-certbot-nginx restic bpytop \
	libssl-dev libffi-dev zlib1g-dev libbz2-dev libreadline-dev \
	libsqlite3-dev liblzma-dev llvm libncurses-dev xz-utils tk-dev make \
	librsync-dev lftp rsync net-tools libjpeg-dev libfreetype-dev \
	python3-dev python3-venv python3-pip screen zsh vim gettext ncftp \
	unzip ncurses-term

# postgresql.service is only a meta unit; the cluster normally runs right after
# the package install, but do not rely on it.
systemctl enable --now postgresql
if [[ $(pg_lsclusters -h | awk 'NR==1 {print $4}') != online ]]; then
	read -r pg_ver pg_name _ < <(pg_lsclusters -h)
	pg_ctlcluster "$pg_ver" "$pg_name" start
fi
install -d -m 0755 /var/log/restic

#### sudo #####################################################################

log "installing sudoers fragment"
# Add the actual grants to this file, e.g.
#   deploy ALL=(root) NOPASSWD: PROJECT_CMND
cat > /etc/sudoers.d/project <<'EOF'
Cmnd_Alias PROJECT_CMND = /usr/bin/supervisorctl status*, /usr/bin/supervisorctl restart*, /etc/init.d/nginx reload*
EOF
chmod 0440 /etc/sudoers.d/project
visudo -cf /etc/sudoers.d/project

#### nginx / certbot ##########################################################

rm -f /etc/nginx/sites-enabled/default
systemctl enable --now nginx

# Reload nginx after a certificate renewal (revision-pinned gist).
install -d -m 0755 /etc/letsencrypt/renewal-hooks/post
fetch https://gist.githubusercontent.com/justinhartman/79c527076ce7cc740423eb92b5600d52/raw/5709ad0ff74d713b3ab26c6b7c8999f98838ff0a/01_nginx-reload-post-hook.sh \
	/etc/letsencrypt/renewal-hooks/post/nginx-reload.sh
chmod 0755 /etc/letsencrypt/renewal-hooks/post/nginx-reload.sh

#### needrestart ##############################################################

install -d -m 0755 /etc/needrestart/conf.d
cat > /etc/needrestart/conf.d/apt-dater.conf <<'EOF'
# Restart services after library upgrades instead of prompting, and stop
# needrestart from prompting about a pending kernel.
$nrconf{restart} = 'a';
$nrconf{kernelhints} = -1;
EOF

#### vim ######################################################################

# /etc/vim/vimrc (package conffile) sources this at the end; leave it untouched.
install -d -m 0755 /etc/vim
cat > /etc/vim/vimrc.local <<'EOF'
syntax on
set background=dark
if has("autocmd")
  au BufReadPost * if line("'\"") > 1 && line("'\"") <= line("$") | exe "normal! g'\"" | endif
  filetype plugin indent on
endif
set incsearch
set mouse-=a
EOF
update-alternatives --set editor /usr/bin/vim.basic

#### skeleton #################################################################

log "installing /etc/skel"
fetch https://raw.githubusercontent.com/cruncher/provision/trixie/dl/skel.tar.gz "$tmpdir/skel.tar.gz"
tar -xzf "$tmpdir/skel.tar.gz" -C /etc/skel

#### sshd #####################################################################

log "hardening sshd"
# The drop-in is included at the top of the stock sshd_config, and sshd keeps
# the first value it sees, so these win without forking the package conffile.
# That includes Subsystem: the stock definition comes later and is ignored, so
# sftp file-access logging can be set here.
install -d -m 0755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/99-hardening.conf <<'EOF'
# Based on https://wiki.mozilla.org/Security/Guidelines/OpenSSH and
# https://www.ssh-audit.com/hardening_guides.html#debian_12
HostKey /etc/ssh/ssh_host_ed25519_key
HostKey /etc/ssh/ssh_host_rsa_key

# Public key only, no root login.
AuthenticationMethods publickey
PermitRootLogin no

# Log the key fingerprint and sftp file access.
LogLevel VERBOSE
Subsystem sftp /usr/lib/openssh/sftp-server -f AUTHPRIV -l INFO

KexAlgorithms sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org,gss-curve25519-sha256-,diffie-hellman-group16-sha512,gss-group16-sha512-,diffie-hellman-group18-sha512,diffie-hellman-group-exchange-sha256
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr
MACs hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com,umac-128-etm@openssh.com
HostKeyAlgorithms sk-ssh-ed25519-cert-v01@openssh.com,ssh-ed25519-cert-v01@openssh.com,rsa-sha2-512-cert-v01@openssh.com,rsa-sha2-256-cert-v01@openssh.com,sk-ssh-ed25519@openssh.com,ssh-ed25519,rsa-sha2-512,rsa-sha2-256
# RequiredRSASize 3072
CASignatureAlgorithms sk-ssh-ed25519@openssh.com,ssh-ed25519,rsa-sha2-512,rsa-sha2-256
GSSAPIKexAlgorithms gss-curve25519-sha256-,gss-group16-sha512-
HostbasedAcceptedAlgorithms sk-ssh-ed25519-cert-v01@openssh.com,ssh-ed25519-cert-v01@openssh.com,sk-ssh-ed25519@openssh.com,ssh-ed25519,rsa-sha2-512-cert-v01@openssh.com,rsa-sha2-512,rsa-sha2-256-cert-v01@openssh.com,rsa-sha2-256
PubkeyAcceptedAlgorithms sk-ssh-ed25519-cert-v01@openssh.com,ssh-ed25519-cert-v01@openssh.com,sk-ssh-ed25519@openssh.com,ssh-ed25519,rsa-sha2-512-cert-v01@openssh.com,rsa-sha2-512,rsa-sha2-256-cert-v01@openssh.com,rsa-sha2-256
EOF

# Generate host keys only when missing: replacing them breaks every client's
# known_hosts.
if [[ ! -f /etc/ssh/ssh_host_rsa_key ]]; then
	ssh-keygen -q -t rsa -b 4096 -f /etc/ssh/ssh_host_rsa_key -N ''
fi
if [[ ! -f /etc/ssh/ssh_host_ed25519_key ]]; then
	ssh-keygen -q -t ed25519 -f /etc/ssh/ssh_host_ed25519_key -N ''
fi

awk '$5 >= 3071' /etc/ssh/moduli > "$tmpdir/moduli"
install -m 0644 "$tmpdir/moduli" /etc/ssh/moduli

# Validate first: a broken config must never replace the running sshd.
sshd -t
# reload re-execs and keeps the session this script is running in
if systemctl is-active --quiet ssh; then
	systemctl reload ssh
else
	systemctl start ssh
fi

#### node_exporter ############################################################

log "installing node_exporter"
getent group prometheus >/dev/null || groupadd --system prometheus
getent passwd prometheus >/dev/null \
	|| useradd --system -g prometheus -s /usr/sbin/nologin prometheus

case $(dpkg --print-architecture) in
	amd64) ne_arch=amd64 ;;
	arm64) ne_arch=arm64 ;;
	armhf) ne_arch=armv7 ;;
	i386) ne_arch=386 ;;
	ppc64el) ne_arch=ppc64le ;;
	s390x) ne_arch=s390x ;;
	*) die "node_exporter: unsupported architecture" ;;
esac

ne_tag=$(curl -fsSL https://api.github.com/repos/prometheus/node_exporter/releases/latest \
	| sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p')
[[ -n $ne_tag ]] || die "node_exporter: could not resolve the latest release"
ne_asset="node_exporter-${ne_tag#v}.linux-${ne_arch}"
ne_base="https://github.com/prometheus/node_exporter/releases/download/${ne_tag}"

fetch "$ne_base/${ne_asset}.tar.gz" "$tmpdir/${ne_asset}.tar.gz"
fetch "$ne_base/sha256sums.txt" "$tmpdir/sha256sums.txt"
( cd "$tmpdir" && grep -E "[[:space:]]${ne_asset}\.tar\.gz$" sha256sums.txt | sha256sum -c - )
tar -xzf "$tmpdir/${ne_asset}.tar.gz" -C "$tmpdir"
install -m 0755 "$tmpdir/${ne_asset}/node_exporter" /usr/local/bin/node_exporter

cat > /etc/systemd/system/node_exporter.service <<'EOF'
[Unit]
Description=Prometheus Node Exporter
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=prometheus
Group=prometheus
ExecStart=/usr/local/bin/node_exporter --web.listen-address=:9100
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable node_exporter
systemctl restart node_exporter

#### fail2ban #################################################################

cat > /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
# Debian 12+ has no log files, everything goes to the journal
backend = systemd

# banning after maxretry failures within findtime
bantime  = 1h
maxretry = 5
findtime = 1h

[sshd]
enabled = true
EOF

fail2ban-client -t
systemctl restart fail2ban

#### user files ###############################################################

log "fetching user_add.sh and backup.sh"
fetch https://raw.githubusercontent.com/cruncher/provision/trixie/user_add.sh /root/user_add.sh
fetch https://raw.githubusercontent.com/cruncher/provision/trixie/backup.sh /root/backup.sh
chmod 0700 /root/user_add.sh /root/backup.sh

# Root login is disabled; these keys only matter if it is re-enabled.
install -d -m 0700 /root/.ssh
{
	if [[ -f /root/.ssh/authorized_keys ]]; then
		cat /root/.ssh/authorized_keys
	fi
	curl -fsSL https://github.com/mbi.keys
} | sort -u > "$tmpdir/authorized_keys"
install -m 0600 "$tmpdir/authorized_keys" /root/.ssh/authorized_keys

# Keep an existing password: generating a new one orphans the restic repo.
if [[ ! -s /root/.restic-password ]]; then
	( umask 077; head -c 48 /dev/urandom | base64 | tr -d '\n' > /root/.restic-password )
fi
chmod 0400 /root/.restic-password
if [[ ! -e /root/.restic-ignores ]]; then
	install -m 0600 /dev/null /root/.restic-ignores
fi

log "all done"
