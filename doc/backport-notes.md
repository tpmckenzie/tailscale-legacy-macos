# Backport notes: modern Go/tailscale on OS X 10.9

Working notes from the original port (2026-09-13, tailscale 1.102.4, Go 1.26.6,
target = 2009-era MacBook on 10.9.5). Everything below is encoded in `build.sh`,
but the *reasoning* matters when something breaks after an upgrade.

## The four blockers

A stock Go ≥1.18 `darwin/amd64` binary dies on 10.9 for four independent
reasons. Each has its own fix; all four are needed.

### 1. Post-10.9 libSystem symbols (dyld, hard references)

Go's runtime references libSystem symbols via `cgo_import_dynamic` — these are
**hard** dynamic bindings, and dyld reports only the *first* missing one, so
iterate. Symbols found in practice:

| Symbol | Added in | Used by | Fix |
|---|---|---|---|
| `clock_gettime` (+`_nsec_np`) | 10.12 | `runtime.walltime` | MacPorts legacy-support shim, `-force_load` |
| `notify_is_valid_token` | 10.15 | os/signal drain | `shim/stub.c` (return 0) |

The shim: MacPorts' `legacy-support` port ships
`/opt/local/lib/libMacportsLegacySupport.a` with compat implementations of
10.10–10.13-era libSystem calls. We link it **statically** on the build host.

**Audit method** (do this for every new Go/tailscale version):

```sh
# needs side:
nm -u <binary> | awk '{print $2}' | sed 's/^_//' | sort -u
# provides side (on the target; libSystem.B.dylib is an umbrella — enumerate!)
for f in /usr/lib/libSystem.B.dylib /usr/lib/system/*.dylib /usr/lib/libresolv.9.dylib; \
    do nm -gU "$f"; done | awk '/ T /{print $3}' | sed 's/^_//' | sort -u
# delta = comm -23 needs provides   (mind LC_ALL=C on both)
```

Anything in the delta gets either a shim implementation or a stub in
`shim/stub.c`.

### 2. PIE external links defeat archive resolution

Go defaults to `-buildmode=pie` on darwin. Under PIE, the external linker
bindies undefined symbols against the **build host's SDK dylibs** (which have
everything) before it pulls archive members — so the shim silently doesn't get
linked, and you get a runtime lazy-binding crash instead of a build error.

Fix: `-buildmode=exe` + `-Wl,-force_load,<shim.a>`. Object files (like
`stub.o`) always link; archives need `-force_load` (plain `-Wl,-u,_sym` proved
unreliable here).

Related trap: `CGO_LDFLAGS` is sanitized by cmd/go — absolute `.a` paths are
silently **dropped**. Put archives/objects in `-extldflags` (passed through
verbatim). The nested quoting works because cmd/go's flag splitter honors
inner single quotes.

### 3. macOS-12 IOKit symbol in cgo code

`posture/serialnumber_macos.go` calls `IOServiceGetMatchingService
(kIOMainPortDefault, ...)` — `kIOMainPortDefault` only exists on macOS 12+.
The file *already has* a compat `#define kIOMainPortDefault kIOMasterPortDefault`
gated on `__MAC_OS_X_VERSION_MIN_REQUIRED < 120000` — but that's a **cgo
compile-time** check, and the min-version must be passed to the C compiler,
not just the linker:

```
CGO_CFLAGS=-mmacosx-version-min=10.9
```

With that set, the source's own ifdef does the right thing. (10.9's
`kIOMasterPortDefault` is ancient and fine.)

### 4. crypto/x509 system verifier needs 10.14+

On darwin+cgo, TLS certificate verification goes through the Security
framework (`SecTrustEvaluateWithError`, macOS 10.14+). It fires the first time
tailscaled talks TLS to the control plane — instant SIGTRAP.

Fix (no source-level verifier hacking, real validation preserved): embed the
Mozilla CA bundle and register it as x509 *fallback roots*
(`patches/files/fallbackroots_darwin109.go`), launched with
`GODEBUG=x509usefallbackroots=1`. Go then verifies chains in pure Go against
a real root store and skips the platform verifier entirely
(crypto/x509/verify.go refuses `systemVerify` when the fallback pool replaced
the system pool).

Note the chain: the GODEBUG has **no effect unless the program called
`x509.SetFallbackRoots` first** (crypto/x509/root.go), which tailscale doesn't
do — hence the patch file.

### 4b. Enterprise register-signing (tailscale-specific)

`control/controlclient/sign_supported.go` (tag `darwin && cgo`) pulls
`certstore` → Security.framework constants like
`kSecKeyAlgorithmECDSASignatureDigestX962SHA256` (10.12+). The feature —
machine-certificate-signed RegisterRequests — only activates under an MDM
`MachineCertificateSubject` policy, and can't work on 10.9 anyway
(`SecKeyCreateSignature` is 10.12+). The patch narrows its build tag to
`windows`, making darwin use the stock `sign_unsupported.go` fallback.

## The auth problem this repo sidesteps (and why v1.22 is dead)

The obvious approach — build the newest tailscale that MacPorts' go-1.17 can
compile (v1.22.2, May 2022; v1.24+ needs Go 1.18) — runs beautifully on 10.9
and **cannot log in**:

- Interactive URL auth: browser flow completes, then the client's register poll
  gets `http 410: auth path not found`.
- Auth key: `invalid key: API key does not exist` — with the very same key
  working instantly from a 1.102 client (verified with a userspace-mode
  `tailscaled` instance on the build host).
- Spoofing `RegisterRequest.Version` (capability int 1 → 142) does **not**
  help — v1.22 has no ts2021 noise transport; the legacy plaintext register
  path is what the modern control plane won't serve.

On-the-box v1.22.2 build recipe (still useful for *other* Go programs on 10.9,
or for headscale):

```
CGO_ENABLED=1 CGO_LDFLAGS="-L/opt/local/lib -lMacportsLegacySupport" \
    /opt/local/bin/go-1.17 build -ldflags "-X tailscale.com/version.Long=… -X tailscale.com/version.Short=…"
```

(built binaries then need the legacy-support dylib present at runtime —
it is, via MacPorts).

## Deploy notes

- Daemon flags: `--state=/var/lib/tailscale/tailscaled.state
  --socket=/var/run/tailscaled.socket`; on darwin `--tun` defaults to utun,
  which works on 10.9.
- launchd plist carries `GODEBUG=x509usefallbackroots=1` — losing it revives
  blocker #4 on the first TLS connection.
- Verify end-to-end: `tailscale status`, `tailscale ip -4`, then ping the
  node's 100.x address from another tailnet device.
- Log: `/var/log/tailscaled.log`.

## Snow Leopard (10.6): blocker #0 — the CPU, not the OS

First failure on a real SL Mac is `Illegal instruction` (SIGILL), before any
dyld error: **Go ≥1.26's default amd64 baseline emits POPCNT/SSE4.2**, and
SL-era Macs carry Core 2 CPUs (POPCNT is Nehalem+). Confirmed by disassembly:
a default build contains ~340 POPCNT/CRC32 sites; `GOAMD64=v1` removes the
unconditional ones (the few dozen that remain live inside CPU-feature-
dispatched multi-version functions and never execute on a Core 2).

`MACOS_MIN=10.6 ./build.sh` sets `GOAMD64=v1` + `-mmacosx-version-min=10.6`
automatically.

Known 10.6 symbol gap (beyond the 10.9 set) — all stubbed in `shim/stub.c`:

| Symbol | Why | Stub |
|---|---|---|
| `arc4random_buf` | 10.7+ | real impl via ancient `arc4random()` |
| `xpc_date_create_from_current` | 10.8+ (no public XPC on 10.6) | NULL — Go's `osinit_hack` discards the result |
| `pthread_main_thread_np` | not exported from 10.6 libSystem | real impl: constructor caches `pthread_self()` (constructors run on the main thread) |
| `strnlen`, `dirfd` | POSIX but absent from 10.6 libSystem ($UNIX2003 era) | real, trivial impls |

Go's darwin netpoller uses plain `kevent` (not 10.9-only `kevent64`), so no
kqueue problem. CF/IOKit/Security framework symbols all exist on 10.6.

### 10.6 blocker #2: no unix-socket peer credentials (patch 002)

The 10.6 kernel doesn't implement the `LOCAL_PEERCRED`/`LOCAL_PEERPID` socket
options, so `tailscaled`'s localapi 401s **every** CLI call with
`unix.GetsockoptInt: operation not supported on socket`. Patch
`002-peercred-legacy-kernels.patch`: (a) treat any peercred failure on darwin
as "not implemented" instead of rejecting the connection, and (b) when creds
are nil on darwin, grant read-write as in the pre-peercred era — the socket's
permissions remain the only local access gate. Supported macOS versions never
hit either path (peercred succeeds there). Note the 10.6 nm can't fully parse
the framework dylibs — the dyld-error-driven loop (stub → rebuild → run) is
the reliable audit method.

## Snow Leopard (10.6) outlook (remaining work)

Same architecture; expect a longer delta list (10.6 libSystem predates even
more: `arc4random_buf`?, `pthread_chdir`?, etc. — MacPorts legacy-support
covers a lot). The audit method above is the workflow: build hello → run →
read the dyld error → stub/shim → repeat, then cross-check with the nm delta.
The MacPorts `go-1.17` port also builds on 10.6, so the on-box fallback path
exists there too.

## Upgrade log

### 1.106.4 / Go 1.27.4 (2026-12-07)

- go.mod now requires Go 1.27.4; build.sh's toolchain auto-switch handles it.
- Patches 001 and 002 apply cleanly; `fallbackroots_darwin109.go` compiles unchanged.
- `nm -u` delta against the 1.102.4 release binaries (both flavors): only
  `arc4random`, `pthread_attr_destroy`, `sendmsg`, `socketpair`, `umask`,
  all in libSystem since 10.0-era. No new framework symbols, no new dylibs.
- 10.6 (GOAMD64=v1) build has fewer POPCNT/CRC32 sites than the proven
  1.102.4 build (216 vs 237 in tailscaled), all inside CPU-dispatched code.
- The linker warning "go.o built for newer macOS version (13.0)" is Go's own
  object min-version stamp; the binary's `LC_VERSION_MIN_MACOSX` stays 10.9/10.6.
- build.sh now fails when a patch neither applies nor is already applied,
  and writes the 10.6 flavor straight to `out-macos10.6/`.
- New `scripts/audit.sh` runs at the end of every build and turns the
  manual nm recipe above into a gate: imports are diffed against
  `audit/symbols-<min>.txt` (the hardware-proven 1.102.4 imports plus the
  five reviewed above), linked libraries against the known five, and the
  Mach-O min version is checked. `scripts/release.sh` builds and packages
  everything into `dist/<version>/`.
- In-place upgrade confirmed: installing the 1.106.4 pkg over an existing
  install on macOS 12.7.6 kept the node (reported by the operator).
- Packaging on a macOS 27 build host: every built file carries a `com.apple.provenance`
  xattr that cannot be removed, so `pkgutil --payload-files` lists `._*`
  entries. They are AppleDouble xattr records, not files: Installer folds
  them back into xattrs on extraction. The tarball is written with
  `--no-xattrs` so old `tar` never sees them.
- `pkgbuild` prints `write: Permission denied` a few times on this host;
  the package is still written complete (check with `pkgutil --payload-files`).
