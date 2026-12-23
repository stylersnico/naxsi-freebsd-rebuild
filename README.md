# naxsi rebuild for nginx on FreeBSD

Build [naxsi](https://github.com/wargio/naxsi) as a dynamic module for the **exact nginx version installed by pkg**
(`www/nginx-full`), with your own patches, and switch nginx to it **without a reload**. A pkg trigger rebuilds it
automatically after every nginx upgrade.

Why: the naxsi module shipped with `www/nginx-full` lags behind upstream (1.6 when this was written, upstream 1.8),
and every naxsi version up to 1.8 leaks one client connection per blocked request (see
[Patches](#patches)). In production that meant over 21,000 sockets stuck in CLOSED/CLOSE_WAIT and about 1.4 GB of
worker memory after two days. Anyone who can trigger a block (any scanner) can slowly exhaust `worker_connections`.

Running in production since December 2026 on FreeBSD 15.1 with nginx 1.30.x from the `latest` pkg branch.

## What the script does

- **Verified downloads**
  - nginx source for the installed version from nginx.org, checked with `gpgv` against a pinned keyring. The cached
    tarball is checked again on every run.
  - naxsi `src-with-deps` release tarball, checked against a pinned **SHA-256**.
- **Patches**: applies every `patches/*.patch` (`patch -p1` in the naxsi tree). A hash of the patches is part of the
  build name, so changing a patch triggers a rebuild.
- **`./configure --with-compat`** and `make modules`. Only `--with-compat` matters for binary compatibility of a
  dynamic module with the packaged nginx.
- **Symlink with fallback.** nginx loads naxsi through a symlink. It points to the build for the installed nginx. If
  the build or `nginx -t` fails, it points back to the module shipped by the package, which always matches the
  installed nginx: nginx keeps starting, only without the patches (and the script logs an error).
- **Binary upgrade, never a reload.** When the running master doesn't run the expected module or binary, the script
  sends `USR2`. A new master starts and loads the modules in a fresh process. The old one is only stopped (`QUIT`) once
  the new master and its workers are healthy; otherwise the new one is stopped and the old one kept.
- **Inode check.** To tell whether the running master still runs an old binary, the script compares the inode of the
  master's executable (`fstat`) with `/usr/local/sbin/nginx`. A time comparison is not reliable: pkg gives the new
  binary the package build time as mtime, often older than the master's start.
- **`check` mode**: exit 0 only if nginx runs the patched build for the installed version (for monitoring and
  configuration management). It must run as root to inspect the nginx master.
- **Housekeeping**: keeps the builds of the last 3 nginx/naxsi combinations and the last 2 nginx tarballs. One run at
  a time (`lockf`), logs to syslog with the tag `naxsi-rebuild`.

### Why never a reload

A `reload` (HUP) that swaps one naxsi `.so` for another crashes every worker in a loop (SIGSEGV): nginx `dlopen()`s
modules with `RTLD_GLOBAL`, so a master that already has a naxsi module mapped resolves the new module's symbols to
the old one. It took nginx down for about 35 seconds here. A plain reload is fine as long as the module doesn't
change; to change it, use this script or `service nginx upgrade`.

## Files

| File | Install to |
| --- | --- |
| `naxsi-rebuild.sh` | `/usr/local/sbin/naxsi-rebuild` (0755) |
| `naxsi-build.conf` | `/usr/local/etc/naxsi-build/naxsi-build.conf`: naxsi version and the SHA-256 of its release tarball |
| `patches/*.patch` | `/usr/local/etc/naxsi-build/patches/` |
| `naxsi-rebuild.ucl` | `/usr/local/share/pkg/triggers/naxsi-rebuild.ucl`: pkg trigger (Lua) |
| nginx keyring | `/usr/local/etc/naxsi-build/nginx-keyring.gpg` (see below) |

Builds go to `/var/db/naxsi-build`, the symlink nginx loads is `/usr/local/libexec/nginx-naxsi/ngx_http_naxsi_module.so`.

## Installation

Requirements: `www/nginx-full` (or another nginx package built with `--with-compat`), `gnupg` (for `gpgv`), `pcre2`,
and the base system compiler.

```sh
pkg install gnupg pcre2
install -m 0755 naxsi-rebuild.sh /usr/local/sbin/naxsi-rebuild
mkdir -p /usr/local/etc/naxsi-build/patches
install -m 0644 naxsi-build.conf /usr/local/etc/naxsi-build/
install -m 0644 patches/*.patch /usr/local/etc/naxsi-build/patches/
install -m 0644 naxsi-rebuild.ucl /usr/local/share/pkg/triggers/
```

nginx keyring: download the signing keys listed on <https://nginx.org/en/pgp_keys.html>, check their fingerprints
there, then build the keyring:

```sh
gpg --no-default-keyring --keyring /usr/local/etc/naxsi-build/nginx-keyring.gpg --import <key files>
```

Point nginx at the symlink instead of the package module, in `nginx.conf`:

```nginx
load_module /usr/local/libexec/nginx-naxsi/ngx_http_naxsi_module.so;
```

First run, then check:

```sh
naxsi-rebuild          # builds, switches the symlink, binary upgrade if nginx runs
naxsi-rebuild check    # "OK: nginx <version> with naxsi <version> + patches (<hash>)"
```

To move to another naxsi release, set `NAXSI_VERSION` and `NAXSI_SHA256` in `naxsi-build.conf` (the SHA-256 is
published on the GitHub release page) and run `naxsi-rebuild`.

## The pkg trigger

`naxsi-rebuild.ucl` runs `naxsi-rebuild` at the end of any pkg transaction that installs files in
`/usr/local/libexec/nginx`, i.e. an nginx-full upgrade or reinstall. Note: with pkg 2.9, `path` matches the
**directories** of the installed files; a `path_glob` on `/usr/local/sbin/nginx` never fired.

## Patches

- `0002-libinjection-freebsd-msize.patch`: `MSIZE` is a macro from `<sys/param.h>` on FreeBSD, so a local variable of
  that name in libinjection doesn't compile. Same fix as the `www/nginx` port.
- **Connection leak fix (recommended).** When naxsi blocks a request, it redirects internally to `DeniedUrl` and returns
  `NGX_HTTP_OK`, so the reference taken on the request is never released and the client connection stays open until
  the worker exits. The fix (finalize the request with `NGX_DONE`, like the core `try_files` phase) is proposed upstream
  in [wargio/naxsi#257](https://github.com/wargio/naxsi/pull/257) (branch `fix/deny-redirect-request-leak` of
  [stylersnico/naxsi](https://github.com/stylersnico/naxsi)). Until it is merged and released, add it as a patch:

  ```sh
  fetch -o /usr/local/etc/naxsi-build/patches/0001-deny-redirect-release-request.patch \
      https://github.com/wargio/naxsi/pull/257.diff
  naxsi-rebuild
  ```

  Read the diff before using it. Results here: about 20,500 blocked requests over 2.5 days, 0 leaked sockets,
  0 worker crashes, worker memory flat at about 84 MB.

## Monitoring

`naxsi-rebuild check` is meant for a monitoring check run as root. Two other numbers are worth graphing next to it:
nginx sockets in CLOSED/CLOSE_WAIT (`sockstat -4 -6 -P tcp -s`, a leak shows up there) and `exited on signal` lines in
the nginx error log.

## License

GPL-3.0, like naxsi.
