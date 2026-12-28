#!/bin/sh
#
# naxsi-rebuild - build naxsi as a dynamic module for the installed nginx,
# and point nginx at it.
#
# Why: the naxsi module shipped by www/nginx-full lags behind upstream, and
# upstream 1.8 has unfixed bugs. This script builds the source set in
# naxsi-build.conf (plus patches/*.patch, if any) for the exact nginx version
# installed by pkg.
#
# nginx loads naxsi through a symlink:
#   load_module /usr/local/libexec/nginx-naxsi/ngx_http_naxsi_module.so;
# which points either to our build for the installed nginx version, or to
# the module of the nginx-full package (fallback: always matches the
# installed nginx, so nginx keeps starting, but without the fixes).
#
# Usage:
#   naxsi-rebuild          build if needed, switch the symlink, and do an
#                          nginx binary upgrade (USR2) when the running master
#                          does not run that module or that binary
#                          (pkg trigger, Ansible)
#   naxsi-rebuild check    exit 0 if nginx runs our build for the installed
#                          version, 1 otherwise (Ansible, monitoring)
#
# See README.md for installation. Logs to syslog, tag naxsi-rebuild.

set -eu
PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
export PATH

ETC=/usr/local/etc/naxsi-build
WORK=/var/db/naxsi-build
LINKDIR=/usr/local/libexec/nginx-naxsi
LINK=$LINKDIR/ngx_http_naxsi_module.so
PORTMOD=/usr/local/libexec/nginx/ngx_http_naxsi_module.so
NGINX=/usr/local/sbin/nginx
LOCK=/var/run/naxsi-rebuild.lock

. "$ETC/naxsi-build.conf"
# Source archive of naxsi. Configurations without NAXSI_URL keep building the
# upstream release.
: "${NAXSI_URL:=https://github.com/wargio/naxsi/releases/download/$NAXSI_VERSION/naxsi-$NAXSI_VERSION-src-with-deps.tar.gz}"

log() { logger -t naxsi-rebuild -- "$*"; echo "naxsi-rebuild: $*"; }
err() { logger -p daemon.err -t naxsi-rebuild -- "ERROR: $*"; echo "naxsi-rebuild: ERROR: $*" >&2; }

ngx_version() { "$NGINX" -v 2>&1 | sed -n 's|^nginx version: nginx/||p'; }

NGX_VER=$(ngx_version)
[ -n "$NGX_VER" ] || { err "cannot read the nginx version"; exit 1; }
PHASH=$(cat "$ETC"/patches/*.patch 2>/dev/null | sha256 -q | cut -c1-12)
# Shown by check when patches/ adds local patches to the naxsi source.
LOCAL=""
[ -z "$(ls "$ETC"/patches/*.patch 2>/dev/null)" ] || LOCAL=" + local patches ($PHASH)"
KEY="nginx-$NGX_VER-naxsi-$NAXSI_VERSION-$PHASH"
OUT=$WORK/modules/$KEY.so

current_target() { readlink "$LINK" 2>/dev/null || true; }

master_pid() {
	pid=$(cat /var/run/nginx.pid 2>/dev/null || true)
	[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && echo "$pid" || true
}

# Real path of the naxsi module mapped in the running master.
loaded_module() {
	pid=$(master_pid); [ -n "$pid" ] || return 0
	procstat -v "$pid" 2>/dev/null | grep -o '/[^ ]*naxsi[^ ]*\.so' | head -1
}

# True when the running master does not run the installed binary (pkg
# replaced /usr/local/sbin/nginx and nothing restarted it). Compares the
# inode of the master's executable with the installed file: pkg gives the
# new binary the package's build time as mtime, often older than the
# master's start, so a time comparison missed the nginx-full 1.30.9_1 ->
# 1.30.9_2 upgrade on 2026-12-18. The time comparison is kept as a fallback
# for when fstat cannot show the executable.
master_outdated() {
	pid=$(master_pid); [ -n "$pid" ] || return 1
	run_ino=$(fstat -p "$pid" 2>/dev/null | awk '$4 == "text" { print $6; exit }')
	if [ -n "$run_ino" ]; then
		[ "$run_ino" != "$(stat -f %i "$NGINX")" ]
		return
	fi
	age=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ') || return 1
	[ -n "$age" ] || return 1
	start_s=$(( $(date +%s) - age ))
	bin_s=$(stat -f %m "$NGINX")
	[ "$bin_s" -gt "$start_s" ]
}

if [ "${1:-}" = "check" ]; then
	# Without root, kill -0, ps and procstat cannot see the nginx master and
	# the checks below would silently pass on the symlink alone.
	if [ "$(id -u)" -ne 0 ]; then
		echo "naxsi-rebuild: NOT OK: check must run as root to inspect the nginx master"
		exit 1
	fi
	t=$(current_target)
	if [ "$t" != "$OUT" ] || [ ! -f "$OUT" ]; then
		echo "naxsi-rebuild: NOT OK: $LINK -> ${t:-missing}, expected $OUT"
		exit 1
	fi
	if master_outdated; then
		echo "naxsi-rebuild: NOT OK: nginx master runs an older binary than $NGX_VER"
		exit 1
	fi
	if [ -n "$(master_pid)" ] && [ "$(loaded_module)" != "$OUT" ]; then
		echo "naxsi-rebuild: NOT OK: nginx master runs $(loaded_module), expected $OUT"
		exit 1
	fi
	echo "naxsi-rebuild: OK: nginx $NGX_VER with naxsi $NAXSI_VERSION$LOCAL"
	exit 0
fi

# One run at a time (pkg trigger and Ansible may overlap).
if [ "${NAXSI_REBUILD_LOCKED:-}" != 1 ]; then
	NAXSI_REBUILD_LOCKED=1 exec lockf -k -t 1800 "$LOCK" "$0" "$@"
fi

mkdir -p "$WORK/dist" "$WORK/modules" "$LINKDIR"

build() {
	src=$WORK/src/$KEY
	rm -rf "$src"; mkdir -p "$src"
	ntar=$WORK/dist/nginx-$NGX_VER.tar.gz
	xtar=$WORK/dist/naxsi-$NAXSI_VERSION.tar.gz

	# nginx source: verified with the nginx.org signing keys (keyring pinned
	# in $ETC). The cached copy is verified again on every run.
	[ -f "$ntar" ] || fetch -q -o "$ntar.part" "https://nginx.org/download/nginx-$NGX_VER.tar.gz"
	[ -f "$ntar.part" ] && mv "$ntar.part" "$ntar"
	fetch -q -o "$ntar.asc" "https://nginx.org/download/nginx-$NGX_VER.tar.gz.asc"
	if ! gpgv --keyring "$ETC/nginx-keyring.gpg" "$ntar.asc" "$ntar" >/dev/null 2>&1; then
		rm -f "$ntar" "$ntar.asc"
		err "bad or missing PGP signature for nginx-$NGX_VER.tar.gz"; return 1
	fi

	# naxsi source: SHA-256 pinned in naxsi-build.conf.
	[ -f "$xtar" ] || fetch -q -o "$xtar.part" "$NAXSI_URL"
	[ -f "$xtar.part" ] && mv "$xtar.part" "$xtar"
	if [ "$(sha256 -q "$xtar")" != "$NAXSI_SHA256" ]; then
		rm -f "$xtar"
		err "SHA-256 mismatch for $NAXSI_URL"; return 1
	fi

	tar -xzf "$ntar" -C "$src"
	mkdir -p "$src/naxsi"; tar -xzf "$xtar" -C "$src/naxsi"
	xdir=$(dirname "$(find "$src/naxsi" -type d -name naxsi_src | head -1)")
	[ -d "$xdir/naxsi_src" ] || { err "naxsi_src not found in the naxsi archive"; return 1; }
	for p in "$ETC"/patches/*.patch; do
		[ -f "$p" ] || continue
		patch -s -p1 -d "$xdir" < "$p" || { err "patch $(basename "$p") does not apply"; return 1; }
	done

	# Only --with-compat matters for binary compatibility of a dynamic
	# module; pcre is needed by naxsi. -Wno-error: nginx builds with
	# -Werror and naxsi 1.8 triggers clang warnings (1-bit int bitfields).
	cd "$src/nginx-$NGX_VER"
	./configure --with-compat --with-pcre \
		--with-cc-opt="-I/usr/local/include -Wno-error" --with-ld-opt="-L/usr/local/lib" \
		--add-dynamic-module="$xdir/naxsi_src" > "$src/configure.log" 2>&1 \
		|| { err "configure failed, see $src/configure.log"; return 1; }
	make -j"$(sysctl -n hw.ncpu)" modules > "$src/make.log" 2>&1 \
		|| { err "build failed, see $src/make.log"; return 1; }
	install -m 0644 objs/ngx_http_naxsi_module.so "$OUT.tmp"
	mv "$OUT.tmp" "$OUT"
	cd /; rm -rf "$WORK/src"
	log "built naxsi $NAXSI_VERSION$LOCAL for nginx $NGX_VER"
}

switch_to() {
	ln -sfh "$1" "$LINK.new" && mv -h "$LINK.new" "$LINK"
}

rc=0
if [ ! -f "$OUT" ]; then
	build || rc=1
fi

if [ "$rc" -eq 0 ]; then
	switch_to "$OUT"
	if ! "$NGINX" -t >/dev/null 2>&1; then
		err "nginx -t fails with $OUT: $("$NGINX" -t 2>&1 | grep -m1 emerg || true)"
		rc=1
	fi
fi

if [ "$rc" -ne 0 ]; then
	# Keep nginx startable: the package module always matches the installed
	# nginx (a previous build may be for an older nginx).
	switch_to "$PORTMOD"
	if "$NGINX" -t >/dev/null 2>&1; then
		err "falling back to $PORTMOD: naxsi fixes NOT active"
	else
		err "nginx -t still fails after fallback: $("$NGINX" -t 2>&1 | grep -m1 emerg || true)"
		exit 1
	fi
fi

# Binary upgrade (USR2): a new master is exec'ed and loads the modules in a
# fresh process, then the old master is stopped once the new one is healthy.
# Never use a reload (HUP) to change the naxsi module: nginx dlopen()s
# modules RTLD_GLOBAL, so a master that already has another naxsi .so
# mapped resolves the new module's symbols to the old one and every worker
# crashes (SIGSEGV loop, nginx down; seen on 2026-12-12).
ngx_upgrade() {
	old=$(master_pid); errlog=/var/log/nginx/error.log
	size=$(stat -f %z "$errlog" 2>/dev/null || echo 0)
	kill -USR2 "$old" || { err "USR2 to nginx master $old failed"; return 1; }
	new=""; i=0
	while [ $i -lt 20 ]; do
		sleep 0.5; i=$((i + 1))
		if [ -f /var/run/nginx.pid.oldbin ]; then
			new=$(cat /var/run/nginx.pid 2>/dev/null || true)
			[ -n "$new" ] && [ "$new" != "$old" ] && kill -0 "$new" 2>/dev/null && break
			new=""
		fi
	done
	[ -n "$new" ] || { err "new nginx master did not start, old master $old kept"; return 1; }
	sleep 3
	if ! kill -0 "$new" 2>/dev/null || ! pgrep -P "$new" >/dev/null \
	    || tail -c +"$((size + 1))" "$errlog" 2>/dev/null | grep -q "exited on signal"; then
		err "new nginx master $new unhealthy (workers crashing), stopping it and keeping $old"
		kill -TERM "$new" 2>/dev/null || true
		return 1
	fi
	kill -QUIT "$old"
	log "nginx upgraded: master $new, naxsi $(loaded_module)"
}

if [ -n "$(master_pid)" ]; then
	if master_outdated || [ "$(loaded_module)" != "$(realpath "$LINK")" ]; then
		ngx_upgrade || rc=1
	else
		log "up to date: nginx $NGX_VER runs $(loaded_module)"
	fi
fi
[ "$rc" -eq 0 ] || exit 1

# Keep only the builds of the last 3 nginx/naxsi combinations.
ls -t "$WORK"/modules/*.so 2>/dev/null | tail -n +4 | while read -r old; do
	[ "$old" = "$OUT" ] || rm -f "$old"
done
ls -t "$WORK"/dist/nginx-*.tar.gz 2>/dev/null | tail -n +3 | xargs rm -f
exit 0
