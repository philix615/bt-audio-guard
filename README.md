# bt-audio-guard

**A tiny user-level watchdog that fixes Bluetooth A2DP stutter after a headset reconnects — by re-initialising the audio link on the host side.**

> ⚠️ **This is a workaround, not a fix. It is not a hardware fault.**
> The real bug lives in BlueZ and is already fixed upstream (BlueZ ≥ 5.88).
> If your distro ships 5.88 or newer, **upgrade first** and you do not need this project.

---

## Symptom

Typical setup:

- Laptop with a MediaTek MT7925 combo card (Wi-Fi + Bluetooth over USB, `btusb` + `btmtk`), or any other adapter.
- TWS / A2DP headset, mostly used in SBC/AAC A2DP sink mode.
- PipeWire + WirePlumber audio stack (PulseAudio users are likely affected too, the bug is in BlueZ).

After the headset goes back into its charging case, goes idle, or the machine suspends and resumes, the headset auto-reconnects — and then **A2DP playback stutters, drops out, or goes silent for roughly 30–60 seconds**. Sometimes it never recovers.

What does **not** help:

- Waiting it out (sometimes it stays broken).
- Restarting the music player.
- Restarting WirePlumber (works, but kills every audio stream on the system).

What **does** help, every time:

```bash
bluetoothctl disconnect <HEADSET_MAC>
bluetoothctl connect    <HEADSET_MAC>
```

Only a **host-initiated** disconnect + connect clears it. Letting the headset reconnect on its own does not. That asymmetry is the fingerprint of stale state on the host side, not a radio problem.

### Log fingerprints

Kernel (sometimes, not always — absence does not disprove the bug):

```
Bluetooth: hci1: ACL packet for unknown connection handle 512
```

BlueZ (this is the decisive one):

```
profiles/audio/a2dp.c:load_remote_sep() Unable to load LastUsed: rseid 2 not found
```

WirePlumber:

```
spa.bluez5: Failure in Bluetooth audio transport /org/bluez/hci1/dev_XX_XX_.../sep2/fd0
spa.bluez5.sink.media: ... connection (...) terminated unexpectedly
```

---

## Root cause

BlueZ 5.87 shipped a regression in how it reloads the **remote A2DP endpoint (SEP) cache**.

- The bad commit is [`912f5efb0dd9`](https://github.com/bluez/bluez/commit/912f5efb0dd9) — *"a2dp: Fix handling of codec capability storage"* (2026-06-15, included in 5.87).
- In `profiles/audio/a2dp.c`, `load_remote_sep()` parses cached codec capabilities with:

  ```c
  for (i = 0, size = strlen(caps); i < size && i >= 2; i += 2)
  ```

  `i` starts at 0, so `i >= 2` is false on the first iteration and **the loop body never runs**. The `if (i != size)` guard then rejects every cached endpoint.
- Net effect: after a reconnect, no remote SEP is restored from cache, the stored `LastUsed` SEID no longer resolves, and BlueZ falls back to a half-initialised A2DP state. Audio starts, but the transport is not properly set up — hence the stutter until something forces a full host-side re-init.
- Upstream fix: [`b7d71e506785`](https://github.com/bluez/bluez/commit/b7d71e506785) — *"a2dp: Fix loading of remote SEP from cache"* (PR [#2290](https://github.com/bluez/bluez/pull/2290), merged 2026-07-10), first released in **BlueZ 5.88**.

### Issue tracker status (as of 2026-11-21)

| Ref | What it is | State |
|---|---|---|
| [#2321](https://github.com/bluez/bluez/issues/2321) | 5.87 regression: A2DP sink fails to connect / no audio (Fedora report, EarFun Air Pro 4) | **open** |
| [#2553](https://github.com/bluez/bluez/issues/2553) | The exact stutter-after-reconnect symptom this repo works around | **closed as stale** 2026-11-12 by the stale bot — *not fixed, not triaged* |
| PR [#2290](https://github.com/bluez/bluez/pull/2290) | The actual code fix | merged, in 5.88 |

The #2553 thread is worth reading: at least three independent reporters (different headsets — JBL, IKEA VAPPEBY, TWS) on CachyOS/Arch and on other distros reached the same `load_remote_sep` conclusion, including packet-level captures showing the audio stream itself is fine.

### Distro availability

| Repo | BlueZ version | Notes |
|---|---|---|
| Arch `extra` | 5.88-1 (2026-11-10) | fixed |
| CachyOS `cachyos-extra` | 5.87-2.1 | lagging at time of writing (2026-11-21) |
| Fedora 44 | 5.87 | affected per #2321 |

If your distro is behind, you can usually pull the Arch build or wait for the rebuild. This watchdog exists for the gap.

Deeper, source-level notes (commit diffs, local journal evidence): [`docs/ROOT-CAUSE.md`](docs/ROOT-CAUSE.md).

---

## Why not just use an existing project?

All three popular MT7925 / Bluetooth-healing projects were evaluated and **none of them covers this failure mode**, because none of them detects "device is connected but the audio transport is broken":

| Project | Trigger | Why it misses this bug |
|---|---|---|
| [moolooite/mt7925e-bt-heal](https://github.com/moolooite/mt7925e-bt-heal) | Adapter disappears from the bus | Our adapter never disappears |
| [boheastill/bt-zombie-healer](https://github.com/boheastill/bt-zombie-healer) | Tracked device absent from `Connected` for > 25 s | Headset stays `Connected: yes` the whole time |
| [Josh-Archer/mt7925-bt-recovery](https://github.com/Josh-Archer/mt7925-bt-recovery) | Firmware download timeout (`-110`) | Different failure entirely; DKMS shim |

They all assume *disconnect* is the symptom. Here the symptom is *stale state while connected* — so the healers never fire, and firmware/driver resets are the wrong hammer anyway (and disruptive: they drop every other Bluetooth device).

---

## How this guard works

Design principles, in order of importance:

1. **Only touches one device** — the headset MAC you configure. No adapter resets, no `modprobe`, no Wi-Fi/network impact, no other peripherals blinking.
2. **Passive** — it never "just reconnects" on a schedule. It acts only when fault evidence appears in the logs.
3. **Cheapest fix first** — `bluetoothctl disconnect` + `connect`. Driver rebinding is optional, off by default, and requires sudo.
4. **De-bounced** — a fault must be seen on N consecutive polls (default 2, i.e. ~30 s), and a cooldown (default 300 s) prevents loops.
5. **Yields to you** — if the device is not in `Paired: yes` state (manual fiddling, re-pairing), it skips instead of fighting you.
6. **User-level, zero sudo** for the default path. Single instance via `flock`.

Detection inputs (inside the lookback window, default 90 s):

- `journalctl -k` → `packet for unknown connection handle`
- `journalctl --user -u wireplumber` → `Missing completion reports`, `Failure in Bluetooth audio transport`, `terminated unexpectedly`

Action: `bluetoothctl disconnect <MAC>`, sleep 3, `bluetoothctl connect <MAC>`, verify `Connected: yes`, log the result.

---

## Install

Requirements: `bash`, `bluetoothctl` (BlueZ), systemd user session (`systemctl --user`), `journalctl`. No root.

```bash
git clone https://github.com/philix615/bt-audio-guard ~/bt-audio-guard
cd ~/bt-audio-guard

# find your headset MAC (pick the one with Icon: audio-headset)
bluetoothctl devices

./install.sh --mac AA:BB:CC:DD:EE:FF

# optional: a second headset as an independent instance
./install.sh --mac 11:22:33:44:55:66 --name bt-audio-guard-2
```

`install.sh` will:

1. copy `bin/bt-audio-guard.sh` to `~/.local/bin/`,
2. write `~/.config/bt-audio-guard/bt-audio-guard.env` (your MAC + knobs),
3. write and reload `~/.config/systemd/user/bt-audio-guard.service`,
4. `systemctl --user enable --now bt-audio-guard`.

Useful flags: `--dry-run` (log decisions, never act), `--no-start` (install only), `--interval N`, `--cooldown N`, `--name NAME` (separate instance/unit — needed for a second headset), `--prefix DIR` (non-standard install root), `--list-devices`.

Verify:

```bash
./install.sh --list-devices          # or: bluetoothctl info <MAC>
~/.local/bin/bt-audio-guard.sh --status
systemctl --user status bt-audio-guard
tail -f ~/.local/state/bt-audio-guard.log
```

Manual (no installer) install is also fine — see `systemd/bt-audio-guard.service`, replace `@EXEC@` and `@ENVFILE@` with absolute paths, put the unit in `~/.config/systemd/user/`, then `systemctl --user daemon-reload && systemctl --user enable --now bt-audio-guard`.

> The reference script keeps the author's own headset MAC as its fallback default. `install.sh` always overrides it via `BT_GUARD_MAC`; if you run the script directly, export the variable yourself.

---

## Configuration

All settings are environment variables. `install.sh` writes them to `~/.config/bt-audio-guard/<name>.env` (`bt-audio-guard.env` by default); edit that file and `systemctl --user restart bt-audio-guard`. The unit loads it through `EnvironmentFile=`; when running the script by hand, `set -a; . <that file>; set +a` first.

| Variable | Default | Meaning |
|---|---|---|
| `BT_GUARD_MAC` | *(required)* | Headset MAC to protect. **Only this device is ever touched.** |
| `BT_GUARD_INTERVAL` | `15` | Poll interval, seconds |
| `BT_GUARD_LOOKBACK` | `90` | Window for "fresh fault" log evidence, seconds |
| `BT_GUARD_STRIKES` | `2` | Consecutive fault hits required before acting |
| `BT_GUARD_COOLDOWN` | `300` | Minimum seconds between two self-heals |
| `BT_GUARD_DRY_RUN` | `0` | `1` = log what would happen, never act |
| `BT_GUARD_ESCALATE` | `0` | `1` = after repeated failures, run `BT_GUARD_REBIND_CMD` |
| `BT_GUARD_ESCALATE_AFTER` | `3` | Failed reconnects before escalation |
| `BT_GUARD_REBIND_CMD` | `/usr/local/bin/bt-rebind.sh` | Rebind helper, must be executable and passwordless-sudo-able |
| `BT_GUARD_LOG` | `$XDG_STATE_HOME/bt-audio-guard.log` | Log path; `install.sh` gives each `--name` its own |
| `BT_GUARD_LOCK` | `$XDG_STATE_HOME/bt-audio-guard.lock` | Single-instance lock path; must differ per instance, otherwise the second one exits immediately |

⚠️ Escalation (driver rebind) **drops every Bluetooth device for a few seconds**. It is off by default for a reason. With the BlueZ bug, escalation should never be needed — if you find yourself enabling it, you are probably looking at a different problem (see *Known limitations*).

### Tuning advice

- Stutters still slip through? Lower `BT_GUARD_STRIKES` to 1 (acts ~15 s sooner) at the cost of more false positives.
- Getting reconnects during *legitimate* audio transport churn? Raise `BT_GUARD_STRIKES` to 3 or the lookback to 120.
- `COOLDOWN` below 180 is not advisable: the headset needs a few seconds to settle.

---

## Logs

`~/.local/state/bt-audio-guard.log` (override with `XDG_STATE_HOME`). It records only startup banners, fault strikes, actions and outcomes — deliberately quiet so it stays readable:

```
[2026-11-20 22:01:27] 执行轻量修复：主机侧 disconnect → connect AA:BB:CC:DD:EE:FF
[2026-11-20 22:01:33] 轻量修复成功：AA:BB:CC:DD:EE:FF 已回连
```

(Yes, messages are in Chinese — it is a personal tool; PRs to localise are welcome.)

`journalctl --user -u bt-audio-guard -n 50` gives the same content via the journal.

---

## Uninstall

```bash
cd ~/bt-audio-guard
./uninstall.sh              # stop + disable + remove unit, keep logs and env
./uninstall.sh --purge      # also remove ~/.local/bin script, env file and log
```

Or manually:

```bash
systemctl --user disable --now bt-audio-guard
rm ~/.config/systemd/user/bt-audio-guard.service
systemctl --user daemon-reload
```

---

## Known limitations

- **Symptomatic, not causal.** It reacts to the failure instead of preventing it. Each intervention momentarily mutes playback (~3–5 s) and can drop the first second of a track.
- **BlueZ ≥ 5.88 is the real answer.** Upgrade before deploying this. Keep the guard only while your distro lags.
- **False negatives are possible.** If `wireplumber` is renamed/restructured or logging levels change, the pattern match may stop firing. Check the log periodically for suspicious silence.
- **False positives are possible** when the headset is genuinely flaky (weak battery, far away, interference) — reconnecting will "fix" nothing, and the cooldown keeps that from becoming a loop, but you will see noise in the log.
- **Assumes one headset.** It protects exactly one MAC. Multi-headset users should add a second instance with a different `--prefix`/unit name.
- **Does not help** if the A2DP profile is entirely missing (`profile connect failed: Device or resource busy`) — that is a different 5.87 regression (#2321) and needs a BlueZ upgrade.
- **Not tested against a bluez ≥ 5.88 host.** There the guard should simply stay silent (no fault logs), but it has not been run long-term there.
- It cannot fix *hardware* problems (dying battery, antenna, 2.4 GHz congestion). Those look different in the logs and are out of scope.
- **Post-5.88 stutter is invisible to this guard.** With the upstream bug fixed, the three fault signatures stop appearing, so the guard goes quiet even if audio still stutters for another reason (codec, link scheduling, coexistence). A connect-triggered reconnect — relink a few seconds after the headset connects — is a different approach and is not part of this repository.

## Verification

Checked against a fresh clone (not the development tree) on CachyOS with systemd 257, 2026-11-27:

| Check | Result |
|---|---|
| `bash -n` on all three scripts | pass |
| `--help`, `--list-devices`, invalid MAC rejected | pass |
| Install into a non-default prefix: env + unit generated, placeholders substituted | pass |
| `--status`, `--once`, `--dry-run` loop | pass |
| Real systemd install with `--name` alongside an existing default instance | pass (per-instance log/lock) |
| `uninstall.sh --purge` leaves no files behind | pass |
| `systemd-analyze verify` on the generated unit | pass (only the expected "ExecStart missing on this host" note) |
| Repository tree and full commit history free of personal identifiers | pass |

What the above does **not** cover:

- **A first install under the default unit name on a machine that already runs one.** The test host's default name was occupied, so the equivalent path was exercised with `--name` and a separate prefix.
- **End-to-end fault triggering.** No synthetic A2DP fault was injected: `--once` and `--dry-run` prove the plumbing and log parsing, not a real heal on demand. The action itself (host-side disconnect + connect) has been exercised in daily use, but not automated inside this test run.
- **Other adapters, headsets and distributions** — see *Tested environment*.

---

## Tested environment

| Component | Version |
|---|---|
| Distro | CachyOS (Arch-based), kernel 7.3.0-5-cachyos |
| BlueZ | 5.87-2.1 (`cachyos-extra`), *affected* |
| Adapter | MediaTek MT7925 (`14c3:7925`, BT over `btusb`/`btmtk`, `hci1`) |
| Headset | TWS earbuds (A2DP sink) (A2DP sink, SBC) |
| Audio | PipeWire 1.6.10 + WirePlumber 0.5.18 |
| Guard | running since 2026-10-07; self-heals logged on 2026-10-17, 2026-10-25, 2026-11-20 (×2) |

Recovery time in the field: headset back in `Connected: yes` within 6–8 s of the action; audible stutter stops immediately after.

---

## 中文要点（Chinese summary）

- **症状**：耳机放回充电盒/闲置/挂起恢复后自动回连，A2DP 声音卡顿 30–60 秒甚至一直不恢复；只有主机侧 `disconnect`+`connect` 能解，耳机自己重连没用。
- **根因**：BlueZ 5.87 的回归（提交 `912f5efb0dd9`）。`a2dp.c` 的 `load_remote_sep()` 里循环条件写成 `i < size && i >= 2`，循环体一次都不执行 → 远端 SEP 缓存永远加载失败 → 日志 `Unable to load LastUsed: rseid N not found` → A2DP 半初始化状态。对应 issue #2321（仍 open）；症状贴 #2553 被 stale bot 于 2026-11-12 关闭（**不是修复**）。
- **正解**：升级到 BlueZ ≥ 5.88（上游 `b7d71e506785`，PR #2290）。Arch `extra` 已是 5.88；CachyOS `cachyos-extra` 在本项目写作时（2026-11-21）仍是 5.87。
- **本项目是什么**：一个用户级、零 sudo 的守护进程，只盯**一个**耳机 MAC，检测到故障日志特征并连续两轮确认后，做一次主机侧 `disconnect`+`connect`。不碰适配器、不碰驱动、不影响其他蓝牙设备和 Wi-Fi。
- **不是硬件问题**，也不替代升级；它只是 BlueZ 5.88 到手之前的过渡。
- 安装：`./install.sh --mac AA:BB:CC:DD:EE:FF`；日志 `~/.local/state/bt-audio-guard.log`；卸载 `./uninstall.sh`。

---

## License

MIT — see [LICENSE](LICENSE).

## Credits

- BlueZ maintainers and reporters in [#2321](https://github.com/bluez/bluez/issues/2321) and [#2553](https://github.com/bluez/bluez/issues/2553) — the root-cause analysis and the packet captures are theirs.
- The reconnect workaround itself has been floating around BlueZ/Arch forums for years; this repo only automates it safely.
