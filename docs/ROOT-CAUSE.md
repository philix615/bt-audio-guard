# Root cause — verified notes

These notes back the claims in `README.md`. Everything here was checked against upstream sources and this machine's journal on 2026-11-21.

## 1. The regression

Upstream BlueZ commit [`912f5efb0dd9`](https://github.com/bluez/bluez/commit/912f5efb0dd9)
*"a2dp: Fix handling of codec capability storage"* (2026-06-15) rewrote the
capability parser in `profiles/audio/a2dp.c` as:

```c
for (i = 0, size = strlen(caps); i < size && i >= 2; i += 2) {
```

`i` starts at `0`, so `i >= 2` is false immediately: the body never executes,
`i` stays `0`, and the following `if (i != size) continue;` discards every
cached remote endpoint.

Consequence in `load_remote_sep()`: no remote SEP is registered from the cache,
so the `LastUsed` SEID lookup fails:

```c
sep = queue_find(chan->seps, match_seid, &rseid);
if (!sep) {
    warn("Unable to load LastUsed: rseid %u not found", rseid);
    return;
}
```

The A2DP channel then comes up without its cached endpoint state. Audio
"works" but the transport is misconfigured — audible as stutter/dropouts
until a host-initiated disconnect + connect rebuilds the whole channel.

The commit is included in 5.87 (released 2026-07-07).

## 2. The fix

Commit [`b7d71e506785`](https://github.com/bluez/bluez/commit/b7d71e506785)
*"a2dp: Fix loading of remote SEP from cache"* (2026-07-10, PR
[#2290](https://github.com/bluez/bluez/pull/2290)) replaces the loop with:

```c
size = strlen(caps);
...
if (size % 2 || size / 2 > (int) sizeof(data)) { ... continue; }
for (i = 0; i < size; i += 2) { ... }
```

Verified by diffing `profiles/audio/a2dp.c` between tags `5.87` and `5.88`
(the `i >= 2` condition is gone in 5.88). First release containing it: **5.88**
(2026-11-05).

## 3. Issue status

| Issue | State | Comment |
|---|---|---|
| [#2321](https://github.com/bluez/bluez/issues/2321) | open | Raised against 5.87 on Fedora; same `load_remote_sep` cache path. Reporters identify `912f5efb0dd9`. |
| [#2553](https://github.com/bluez/bluez/issues/2553) | closed | Closed 2026-11-12 by the stale bot, not by a fix. Contains independent confirmations on CachyOS/MT7925 with packet captures. |
| PR [#2290](https://github.com/bluez/bluez/pull/2290) | merged | The fix. |

## 4. Local evidence

Headset `AA:BB:CC:DD:EE:FF` (TWS earbuds (A2DP sink)), adapter MediaTek MT7925,
BlueZ 5.87-2.1 on CachyOS. Journal, 2026-11-21:

```
bluetoothd[974]: profiles/audio/a2dp.c:load_remote_sep() Unable to load LastUsed: rseid 2 not found
wireplumber[335267]: spa.bluez5: Failure in Bluetooth audio transport /org/bluez/hci1/dev_B9_28_62_2D_DA_83/fd0
kernel: Bluetooth: hci1: ACL packet for unknown connection handle 512
```

and the guard log showing that a host-side reconnect clears it:

```
[2026-11-20 22:01:27] 执行轻量修复：主机侧 disconnect → connect AA:BB:CC:DD:EE:FF
[2026-11-20 22:01:33] 轻量修复成功：AA:BB:CC:DD:EE:FF 已回连
```

## 5. What this is *not*

- Not an MT7925 firmware defect: same `load_remote_sep` line appears on other
  adapters/headsets in #2553.
- Not a PipeWire/WirePlumber defect: restarting WirePlumber clears it only
  because it forces the A2DP channel to be torn down and re-created.
- Not fixed by `rm -rf /var/lib/bluetooth/*` re-pairing: the bug re-triggers on
  the next reconnect because the cache path is exercised again.
