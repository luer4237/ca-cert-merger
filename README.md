# ca-cert-merger

[简体中文](README.zh-CN.md) | English

> A Magisk / KernelSU module that merges every certificate found in `/data/local/cacerts`
> into the Android system CA store.

[![Platform](https://img.shields.io/badge/platform-Magisk%20%7C%20KernelSU-blue)]()
[![Android](https://img.shields.io/badge/Android-14%2B-green)]()

Add, inspect and toggle certificates from a phone-side WebUI — no `adb`, no repacking, no renaming.
Nothing is ever written to a physical partition: the merge lives in a `tmpfs` and disappears on reboot.

---

## How it works

```
/data/local/cacerts/*            system CA store (149 certs)
         │                                │
         └──────────────┬─────────────────┘
                        ▼
              tmpfs: 149 + N certs
                        ▼
        bind-mount over the real store
                        ▼
   injected into init + zygote mount namespaces
```

On boot, `post-fs-data.sh` runs before zygote spawns any app:

1. Creates a `tmpfs` at `/data/local/tmp/ca-cert-merger-{apex,system}`
2. Copies the **existing** system certificates into it (never drops them)
3. Copies every certificate from `/data/local/cacerts` on top
4. Fixes owner / mode / SELinux label to match the target directory
5. `bind`-mounts the result over both system CA stores
6. Repeats the bind inside the `init` and `zygote` mount namespaces
7. Unmounts the tmpfs source — the bind holds its own reference, so the merge survives
8. On reboot, tmpfs is gone. System partitions were never touched.

Both stores are patched because Android 14+ moved the real trust store into an APEX:

| Path | Used by |
|---|---|
| `/apex/com.android.conscrypt/cacerts` | Conscrypt — Java `SSLContext`, OkHttp, WebView, most apps |
| `/system/etc/security/cacerts` | Clients with hardcoded paths — Flutter/dart:io `HttpClient`, some native BoringSSL builds |

## Requirements

- Magisk ≥ 20.4 or KernelSU
- Android 14+ (the APEX store detection is conditional, older layouts still work via `/system`)
- Root

## Install

```sh
# package it
cd modules && ./build.sh ca-cert-merger

# install
adb push local/ca-cert-merger.zip /data/local/tmp/
adb shell 'su -c "/data/adb/ksud module install /data/local/tmp/ca-cert-merger.zip"'
adb reboot
```

First boot creates `/data/local/cacerts` as `shell:shell 0775`, so `adb push` can write to it
without `su`.

## WebUI

KernelSU only (Magisk has no WebUI support). After install and reboot, the module card in the
KernelSU manager shows an **Open** button.

Three tabs:

**我的证书 (My certs)** — every file in `/data/local/cacerts`, grouped as one row each, showing the
parsed CN, filename, and computed hash. A toggle on the right enables/disables that certificate.

**＋ 导入证书** — pick one or more certificate files from the phone; they are written into
`/data/local/cacerts` and show up immediately. PEM / DER / PEM bundles are all accepted, and
filenames are sanitized to `[A-Za-z0-9._-]` (path separators are stripped, leading dots prefixed)
before writing. Large files above ~1 MB are rejected to stay within the shell argument limit.
Imported certs are not auto-merged — press **重新合并** (or reboot) to activate them.

**× (delete)** on each row removes that file from `/data/local/cacerts` after a confirmation,
then re-runs the merge so the certificate stops being trusted immediately. The filename is
validated against `[A-Za-z0-9._-]` before being used in the shell command.

**系统证书 (System certs)** — browse the certificates already in the system store. The hash list
loads instantly; names are filled in from a background warm cache (see below). Same toggle:
turning one off removes it from the merged result (useful for testing a client against a smaller
trust store, or for killing a CA you don't want trusted).

**日志 (Log)** — last 100 lines of the merge log.

Plus a status card (user cert count, merged total, mount state of both stores) and a **重新合并**
button that re-runs the merge immediately — no reboot.

### Certificate formats

The module parses each file and derives the required `<subject_hash_old>.0` name itself. Supported:

| Input | Notes |
|---|---|
| PEM (`.pem` `.crt` `.cer`) | single certificate |
| PEM bundle | multiple concatenated certs — each one is split out and merged separately |
| DER (binary) | detected automatically, no extension needed |
| Any filename | name is irrelevant; the hash comes from the certificate body |

Parsing is pure shell (`od` + `awk` + `md5sum`) — stock Android has no `openssl`. Verified against
all 150 system certificates: hash matches the filename every time.

### CLI

The page is a thin layer over `cli.sh`, which works from a shell too:

```sh
sh /data/adb/modules/ca-cert-merger/cli.sh status       # key=value state
sh /data/adb/modules/ca-cert-merger/cli.sh users        # user certs + metadata + on/off
sh /data/adb/modules/ca-cert-merger/cli.sh system 300   # system store listing
sh /data/adb/modules/ca-cert-merger/cli.sh sysmeta HASH # parse one system cert by hash
sh /data/adb/modules/ca-cert-merger/cli.sh warm         # warm the metadata cache
sh /data/adb/modules/ca-cert-merger/cli.sh syslist      # cache progress + contents
sh /data/adb/modules/ca-cert-merger/cli.sh meta PATH    # parse one file
sh /data/adb/modules/ca-cert-merger/cli.sh toggle HASH  # enable/disable by hash
sh /data/adb/modules/ca-cert-merger/cli.sh apply        # re-merge now (current mounts)
sh /data/adb/modules/ca-cert-merger/cli.sh reboot soft  # KernelSU soft reboot (re-runs post-fs-data)
sh /data/adb/modules/ca-cert-merger/cli.sh reboot full  # full reboot
sh /data/adb/modules/ca-cert-merger/cli.sh log 40
```

### Reboot after changes

After importing, deleting or toggling a certificate the WebUI asks whether to reboot:

- **立即软重启** — `ksud soft-reboot`. KernelSU re-runs `post-fs-data`, so the whole merge
  (including new/deleted certs and the namespace bind mounts) is rebuilt **without rebooting
  Android/Zygote**. Fastest and least disruptive.
- **完整重启** — normal `reboot`.
- **稍后重启** — dismiss, nothing happens.

Both reboot commands are launched detached (`nohup ... &`) with a 1-second delay so the WebUI's
exec bridge returns before the system stops. They are also callable from the CLI as shown above.

Disabled hashes are stored one per line in `/data/local/cacerts/.disabled`.

### Metadata cache

Opening the WebUI fires `warm`, which keeps parsed system-cert metadata in a cache under
`/data/local/tmp/.ccm-warm/`. That path is on the `/data` partition, so the cache **survives
reboots** — it is not a tmpfs.

| File | Content |
|---|---|
| `meta.tsv` | `hash \t CN \t issuer \t notAfter`, one row per cert (streamed while parsing) |
| `index.tsv` | fingerprint index: `hash \t size \t source` |
| `ver` | `CACHE_VER=1` — bump invalidates the cache |
| `done` | completion marker |
| `lock.d/` | atomic `mkdir` lock + timestamp (5-minute stale timeout) |

On each `warm` the current store is indexed with a single `find -printf` pass (~0.07 s) and compared
to `index.tsv`:

| Situation | Action |
|---|---|
| version / index / body missing | full rebuild (~40 s, background) |
| fingerprint identical | `already done` — no work (~0.3 s) |
| a few certs added/changed | incremental — only those are parsed, rest of cache reused |
| stale entries (cert removed) | dropped from cache |
| differences > `max(20, total/4)` | full rebuild |

`hash + size` is used as the fingerprint instead of hash alone: the filename is a
`subject_hash_old` derived from the subject DN, so a cert whose subject stays the same but whose
body changes would keep the same name — `size` catches that.

Concurrency uses an atomic `mkdir` lock because toybox `flock` cannot operate on this shell's
fds, and fork-level PID checks are unreliable in Android's `su -c`; a stale lock older than five
minutes is cleared automatically.

The UI polls `syslist` once a second while `DONE=0`; when the cache is already complete it shows
`n/n · 缓存命中` and does not poll at all.

## Usage

```sh
# 1) drop certificates in — any name, any of PEM / DER / bundle
adb push myca.pem /data/local/cacerts/

# 2) reboot — post-fs-data only runs at boot
adb reboot

# 3) verify
adb shell 'su -c "sh /data/adb/modules/ca-cert-merger/cli.sh users"'
adb shell 'su -c "sh /data/adb/modules/ca-cert-merger/cli.sh status"'
```

Deleting a file and rebooting removes that certificate again.

### Toggling without a reboot

`cli.sh toggle <hash>` plus `cli.sh apply` takes effect immediately, including for apps already
running — the bind is re-injected into every zygote namespace.

```sh
adb shell 'su -c "sh /data/adb/modules/ca-cert-merger/cli.sh toggle 5576d236"'
adb shell 'su -c "sh /data/adb/modules/ca-cert-merger/cli.sh apply"'
```

## Behaviour

| Situation | What happens |
|---|---|
| `/data/local/cacerts` missing | Created on first boot (`shell:shell 0775`, `shell_data_file`) |
| Directory empty | **Skipped entirely** — system CA stores untouched |
| Certificates present | Merged, bound, logged as `Merged N certs into ...` |
| Merged total ≤ 10 | **Refused** — safety valve, tmpfs discarded, stores untouched |
| Re-run manually | Previous own tmpfs layers are unmounted first, no stacking |
| Subdirectories / empty files | Ignored (`-maxdepth 1 -type f -size +0c`) |
| Same certificate, several files | Deduplicated by hash — merged once |
| Parsed certificate | Written as `<hash>.0` regardless of the original filename |
| Unparsable file | Listed in the WebUI as 无法解析, skipped during merge |
| Certificate toggled off | Excluded from the merge, even if the system store has it |
| `.disabled` and other dotfiles | Ignored as cert sources |

**Safety valve.** A real ROM ships 100+ CAs. If the merged result has ≤ 10, the copy must have
failed (APEX not mounted yet, etc.). Binding in that state would blank the trust store and break
HTTPS system-wide — so the module aborts instead.

**Only its own mounts are removed.** `is_our_tmpfs()` checks `/proc/self/mountinfo` and requires the
filesystem type to be `tmpfs` before unmounting, so genuine ROM mounts are never touched.

## Logs

Always `/data/local/tmp/ca-cert-merger.log`, full `set -x` trace, **overwritten each boot**.

```sh
adb shell 'su -c "cat /data/local/tmp/ca-cert-merger.log"'

# mounts in place (expect two self-bind entries)
adb shell 'su -c "grep cacerts /proc/self/mountinfo"'

# visible inside an app's namespace
adb shell 'su -c "P=$(pidof com.android.chrome); nsenter --mount=/proc/$P/ns/mnt -- \
  ls /apex/com.android.conscrypt/cacerts | wc -l"'
```

| Symptom | Cause | Fix |
|---|---|---|
| Log says `No certificate found` | Directory empty, or only dotfiles | Push certs, reboot |
| `Cancelling ... due to safety` | Merged ≤ 10 certs | Check the copy actually happened |
| Cert present but TLS still fails | Filename is not `<hash>.0` | See filename section |
| Nothing happened after install | No reboot | `adb reboot` |
| Two CA modules fighting | Same bind point | Only one CA module at a time |

## Uninstall

```sh
adb shell 'su -c "/data/adb/ksud module uninstall ca-cert-merger"'
adb reboot
adb shell 'su -c "rm -rf /data/local/cacerts"'
```

Everything was a tmpfs bind. No partition was modified, nothing to restore.

## Verified

Redmi K80 (`zorn`) / Android 16 / KernelSU 32680, 2026-11-28:

| Check | Result |
|---|---|
| 149 native + 2 custom certs | 151 in both stores |
| Hash parity with `openssl -subject_hash_old` | 150/150 system certs match, 0 mismatch |
| PEM / DER / bundle / arbitrary filename | All parsed, written as `<hash>.0` |
| Toggle off → re-merge | Cert removed live, store drops 152 → 151, no reboot |
| Toggle on → re-merge | Cert reappears, 151 → 152 |
| Disabling a system cert | Excluded from the merged result |
| Mount type / mode | `tmpfs`, `0755 root:root` (not the tmpfs default 1777) |
| SELinux label | `system_security_cacerts_file` inherited from target |
| Visible in app namespace | Yes, count matches in a freshly started process |
| System certs preserved | Spot-checked, all present |
| Temp dirs / mounts | Fully cleaned up |
| HTTPS after merge | `curl https://www.baidu.com` → 200 |
| Index generation (`find -printf`) | 0.07 s for 150 certs (was 6.73 s with per-file `stat`) |
| Cache hit | `already done` in 0.32 s, no background job |
| Incremental (one cert removed from cache) | Only that cert reparsed, cache restored to 150/150 |
| Stale entry (cert no longer exists) | Dropped from cache on next warm |
| Changed `size` fingerprint | That cert reparsed via incremental path |
| Corrupted `index.tsv` / version mismatch | Full rebuild triggered, 150/150 DONE=1 |
| Concurrent warm | Second call returns `already running` |
| Stale lock (>300 s) | Auto-cleared, cache hit proceeds |
| UI on cache hit | Shows `n/n · 缓存命中`, zero polling calls |
| Import via WebUI (base64 write) | md5 identical, parsed immediately as `Import Test CA` |
| Delete via WebUI | File removed, re-merge triggered, row disappears; injection filename rejected |
| Soft reboot via CLI | `ksud soft-reboot` re-runs `post-fs-data`; device returns with boot_completed=1 |
| Reboot dialog | Shown after import/delete/toggle; soft/full/later all dispatch correctly |
