# naxsi rebuild for nginx on FreeBSD

Builds [naxsi](https://github.com/wargio/naxsi) as a dynamic module for the **exact nginx version installed by pkg**
(`www/nginx-full`), applies the patches in `patches/`, and moves nginx to it with a binary upgrade. A pkg trigger
rebuilds it after every nginx upgrade.

Debian version: [stylersnico/naxsi-debian-rebuild](https://github.com/stylersnico/naxsi-debian-rebuild).

## Why

- The naxsi module of `www/nginx-full` lags behind upstream (1.6 when this was written, upstream 1.8).
- Every naxsi version up to 1.8 leaks one client connection per blocked request (`0001`, see [Patches](#patches)):
  here, 21,000 stuck sockets and 1.4 GB of worker memory after two days.

In production since December 2026 on FreeBSD 15.1, nginx 1.30.x (`latest` pkg branch).

## How it works

- Downloads the nginx source of the installed version (checked with `gpgv`) and the naxsi release (pinned SHA-256),
  applies `patches/*.patch`, builds with `./configure --with-compat`.
- nginx loads naxsi through a symlink, `/usr/local/libexec/nginx-naxsi/ngx_http_naxsi_module.so`. If the build or
  `nginx -t` fails, it points back to the package module: nginx keeps starting, without the patches (error logged).
- Moves nginx to the new module with a binary upgrade (`USR2`), and keeps the old master if the new one is unhealthy.
  Never a reload: swapping a module with a reload crashes every worker (nginx `dlopen()`s modules `RTLD_GLOBAL`).
- Spots a master still running an old binary by inode (pkg sets the binary mtime to the package build time).

## Install

```sh
pkg install gnupg pcre2
install -m 0755 naxsi-rebuild.sh /usr/local/sbin/naxsi-rebuild
mkdir -p /usr/local/etc/naxsi-build/patches
install -m 0644 naxsi-build.conf /usr/local/etc/naxsi-build/
install -m 0644 patches/*.patch /usr/local/etc/naxsi-build/patches/
install -m 0644 naxsi-rebuild.ucl /usr/local/share/pkg/triggers/
```

nginx source keyring: get the keys listed on <https://nginx.org/en/pgp_keys.html>, check the fingerprints, then
`gpg --no-default-keyring --keyring /usr/local/etc/naxsi-build/nginx-keyring.gpg --import <key files>`.

In `nginx.conf`, load the symlink instead of the package module, then build and check:

```nginx
load_module /usr/local/libexec/nginx-naxsi/ngx_http_naxsi_module.so;
```

```sh
naxsi-rebuild          # build, switch the symlink, binary upgrade
naxsi-rebuild check    # OK: nginx <version> with naxsi <version> + patches (<hash>)
```

`naxsi-rebuild check` is meant for monitoring (run as root). Logs go to syslog, tag `naxsi-rebuild`. Another naxsi
release: set `NAXSI_VERSION` and `NAXSI_SHA256` in `naxsi-build.conf`, then run `naxsi-rebuild`. The pkg trigger
fires on any transaction that installs files in `/usr/local/libexec/nginx` (with pkg 2.9, a `path_glob` on the
binary never fired).

## Patches

| Patch | Fix |
| --- | --- |
| `0001` | Connection leak: every blocked request kept its client connection open (upstream [PR #257](https://github.com/wargio/naxsi/pull/257)). |
| `0002` | libinjection: `MSIZE` is a macro on FreeBSD (same fix as the `www/nginx` port). |
| `0003` | multipart: parts with headers other than Content-Disposition were blocked by rule 13 ([#178](https://github.com/wargio/naxsi/issues/178)). |
| `0004` | JSON log: full lines flushed in text format. |

Each patch starts with its description. Changing the patches changes the build name, so `naxsi-rebuild` rebuilds.

## License

GPL-3.0, like naxsi.
