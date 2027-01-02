# naxsi rebuild for nginx on FreeBSD

Builds [naxsi](https://github.com/wargio/naxsi) as a dynamic module for the **exact nginx version installed by pkg**
(`www/nginx-full`) and moves nginx to it with a binary upgrade. A pkg trigger rebuilds it after every
nginx upgrade.

**The source is [my patched fork](https://github.com/stylersnico/naxsi/tree/release-1.8-patched), until upstream is
fixed.** It is naxsi 1.8 plus the fixes listed in
[PATCHES.md](https://github.com/stylersnico/naxsi/blob/release-1.8-patched/PATCHES.md). When an upstream release has
them, `naxsi-build.conf` goes back to it.

Debian version: [stylersnico/naxsi-debian-rebuild](https://github.com/stylersnico/naxsi-debian-rebuild).

## Why

- The naxsi module of `www/nginx-full` lags behind upstream (1.6 when this was written, upstream 1.8).
- naxsi 1.8, the last release, has bugs that are not fixed upstream (see [Fixes and tests](#fixes-and-tests)). The
  connection leak alone left 21,000 stuck sockets and 1.4 GB of worker memory after two days here.

In production since December 2026 on FreeBSD 15.1, nginx 1.30.x (`latest` pkg branch), with all the fixes since
December 28.

## How it works

- Downloads the nginx source of the installed version (checked with `gpgv`) and the naxsi source (pinned SHA-256),
  builds with `./configure --with-compat`.
- nginx loads naxsi through a symlink, `/usr/local/libexec/nginx-naxsi/ngx_http_naxsi_module.so`. If the build or
  `nginx -t` fails, it points back to the package module: nginx keeps starting, without the fixes (error logged).
- Moves nginx to the new module with a binary upgrade (`USR2`), and keeps the old master if the new one is unhealthy.
  Never a reload: swapping a module with a reload crashes every worker (nginx `dlopen()`s modules `RTLD_GLOBAL`).
- Spots a master still running an old binary by inode (pkg sets the binary mtime to the package build time).

## Install

```sh
pkg install gnupg pcre2
install -m 0755 naxsi-rebuild.sh /usr/local/sbin/naxsi-rebuild
mkdir -p /usr/local/etc/naxsi-build/patches
install -m 0644 naxsi-build.conf /usr/local/etc/naxsi-build/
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
naxsi-rebuild check    # OK: nginx <version> with naxsi <version>
```

`naxsi-rebuild check` is meant for monitoring (run as root). Logs go to syslog, tag `naxsi-rebuild`. Another naxsi
version: set `NAXSI_VERSION` and `NAXSI_SHA256` in `naxsi-build.conf`, then run `naxsi-rebuild`. The pkg trigger
fires on any transaction that installs files in `/usr/local/libexec/nginx` (with pkg 2.9, a `path_glob` on the
binary never fired).

## Upgrade from the version with `patches/`

The patches are now in the fork. **Remove the old ones first**, or the build fails and nginx falls back to the package
module: `rm /usr/local/etc/naxsi-build/patches/000[1-4]-*.patch`, then install the new script and `naxsi-build.conf`,
and run `naxsi-rebuild`.

## Fixes and tests

The fork is naxsi 1.8 plus 11 fixes, none merged upstream yet. Full list, severities, tests and limits:
[PATCHES.md](https://github.com/stylersnico/naxsi/blob/release-1.8-patched/PATCHES.md).

| Fixes in `1.8-p2` | |
| --- | --- |
| WAF bypasses | Body of `DELETE`/`GET`/`OPTIONS` never inspected; regex whitelists applied to every zone; JSON values checked under another key; rest of the body skipped after a JSON error (rule 15 whitelisted); multipart `filename=""` (rule 1501 whitelisted) |
| Robustness | Connection leak on blocked requests ([PR #257](https://github.com/wargio/naxsi/pull/257)); out-of-bounds read; endless loop on a regex that matches an empty string |
| Others | multipart false positive ([#178](https://github.com/wargio/naxsi/issues/178)); JSON log format; build on FreeBSD |

More requests are inspected than with 1.8: watch the naxsi log for new false positives after the switch.

- **Made with Claude Code**: I bring the machines, the logic and the tests, Claude (Opus 5.5 and 5.6, Anthropic) writes
  the code. I went over the fixes myself, and the naxsi maintainer approved them on 28 December 2026 in
  [PR #258](https://github.com/wargio/naxsi/pull/258) (all but the FreeBSD build fix, not merged yet).
- **Fixes tested** with 792 tests (760 from upstream, 32 new) on Debian 13 (gcc 14.2, ASan + UBSan, 0 reports) and on
  FreeBSD 15.1 (clang 19), nginx 1.30.9; 1.5 million fuzzed requests without a crash.
- **Script tested**: first build, `check`, local patch with a `USR2` upgrade and wrong checksum, in an isolated folder
  with the packaged nginx 1.30.9 on FreeBSD 15.1 (clang 19), fallback to the package module included. In
  production, the same code was built from the 1.8 release plus patch files; the pkg trigger has not changed.

To add your own patches, put `*.patch` files in `/usr/local/etc/naxsi-build/patches/`: they are applied on
top (`-p1`), and changing them triggers a rebuild.

## License

GPL-3.0, like naxsi.
