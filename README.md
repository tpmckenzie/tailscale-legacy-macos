# tailscale-legacy-macos

Run a **current Tailscale client natively on ancient macOS** — proven on OS X
10.9 Mavericks (2013), joining a 2026 tailscale.com tailnet as a first-class
node (WireGuard tunnel, `tailscale up --authkey`, MagicDNS, the works).

Built with tailscale **1.106.4** / Go **1.27.4** (first proven on hardware with 1.102.4 / Go 1.26.6) targeting
`darwin/amd64`, deploying from a modern Mac (arm64, Xcode clang).

## Why this exists

Official Tailscale needs macOS 10.15+ (Go's floor), and MacPorts' tailscale
port is `known_fail` on 10.9 ("needs Go 1.26, this macOS runs nothing newer
than Go 1.17"). The last version buildable on-target (v1.22.2) can no longer
authenticate: the 2026 control plane rejects its legacy plaintext register
transport (`http 410: auth path not found` / `API key does not exist`).

The twist: modern Go binaries fail on 10.9 for exactly **four** patchable
reasons (see [doc/backport-notes.md](doc/backport-notes.md)). Fix those and
current tailscale runs fine — 17 years of OS underneath, zero spoofing.

## Quickstart

**Install without building** — grab the
[release](https://github.com/startergo/tailscale-legacy-macos/releases), copy
to the old Mac, then either:

```sh
# .pkg (GUI Installer, or:)          sudo installer -pkg tailscale-1.106.4-macos10.9.pkg -target /
# tarball:                           tar xzf …tar.gz && cd … && sudo AUTHKEY=tskey-… ./install.sh
# Snow Leopard (Core 2 CPUs):        use the *-macos10.6.pkg — GOAMD64=v1 flavor
```

Both install to `/usr/local/bin` (self-contained binaries — no MacPorts
needed), load the launchd daemon, keep any existing state, and can join with
an auth key in the same step. Remove with `scripts/uninstall.sh`.

**Build from source** (on a modern Mac; needs Xcode CLT + go ≥ go.mod's requirement):

```sh
./shim/fetch-shim.sh old-mac          # once: pull MacPorts' compat lib from the target
./build.sh 1.106.4                       # → out/tailscale{,d}  (MACOS_MIN=10.6 → out-macos10.6/)
./installer/build-pkg.sh                 # optional: flat .pkg
./deploy/install.sh old-mac tskey-auth-...   # remote install + launchd + join
```

Smoke-test the toolchain against a target before the big build:

```sh
SMOKE_HOST=old-mac ./build.sh
```

The daemon **must** keep `GODEBUG=x509usefallbackroots=1` in its environment
(handled by the included launchd plist).

## Repo layout

```
build.sh                            one-shot cross-compile (+ audit)
scripts/release.sh                  build + package both flavors into dist/<version>/
scripts/audit.sh                    check binaries against what old Macs provide
audit/symbols-10.{9,6}.txt          imported symbols reviewed for each target
.github/workflows/tailscale-update.yml   daily check for new tailscale releases
shim/stub.c                         C stubs for post-10.9 libSystem symbols
shim/fetch-shim.sh                  fetch MacPorts legacy-support from the target
patches/001-sign-buildtags.patch    drop 10.14+ keychain register-signing
patches/002-peercred-legacy-kernels.patch  tolerate 10.6/10.7 kernels without peer creds
patches/files/fallbackroots_darwin109.go   embed Mozilla roots, pure-Go TLS verify
deploy/com.tailscale.tailscaled.plist      launchd service (with GODEBUG)
deploy/install.sh                   remote install + join
test/smoke.go                       runtime/networking smoke test
doc/backport-notes.md               the full how-it-works + audit method
```

## Status

| Target | State |
|---|---|
| OS X 10.9 Mavericks (x86_64) | ✅ 1.102.4 running, joined, p2p verified |
| OS X 10.6 Snow Leopard | ✅ 1.102.4 running (Core 2 Duo, GOAMD64=v1), joined on real hardware — needs 4 extra stubs + peercred patch (below) |

1.106.4 (Go 1.27.4) builds with no new patches or stubs: the undefined-symbol
audit against the hardware-proven 1.102.4 binaries adds only `arc4random`,
`pthread_attr_destroy`, `sendmsg`, `socketpair` and `umask`, all present in
10.6/10.9 libSystem. Not yet re-run on the target Macs.

## Updating to a new Tailscale release

```sh
scripts/release.sh latest      # or a version: scripts/release.sh 1.108.2
```

That builds both flavors, audits them, and writes the two `.pkg` installers,
the tarball and `SHA256SUMS` to `dist/<version>/`. Installing a newer pkg (or
running the tarball's `install.sh`) over an older install upgrades it in
place: same machine, same tailnet identity, state in `/var/lib/tailscale`
untouched.

The build stops on purpose when something needs a human:

| Stop | Meaning | What to do |
|---|---|---|
| `patch 00N does not apply` | upstream changed the patched code | refresh the patch against the new source in `src/` |
| `new imported symbols` | new Go/tailscale calls something the old Macs may lack | check it on the target (recipe in the notes); stub/shim it in `shim/stub.c`, or `scripts/audit.sh 10.9 --accept` if it exists there |
| `new linked libraries` | a new framework/dylib dependency | check it exists on 10.9/10.6 |
| `min macOS is …` | the deployment target got lost | check `MACOS_MIN` / `-mmacosx-version-min` flags |

The `tailscale-update` GitHub Action does this daily on a macOS runner: a
new release that passes the audit becomes a PR (`update-<version>`, release
files attached to the run as an artifact); one that stops becomes an issue
with the log. It can also be run by hand from the Actions tab with a version.

Then install on one old Mac first and check `tailscale status`, `tailscale
ip -4` and a ping of its 100.x address from another device before rolling it
out. Bump the default version in `build.sh`/`installer/build-pkg.sh`, rebuild
`out-macos10.6/`, and add a line to the upgrade log in
[doc/backport-notes.md](doc/backport-notes.md).

Not affiliated with Tailscale. Patches here are for personal/legacy-hardware
use; the modified binaries are unsupported upstream.
