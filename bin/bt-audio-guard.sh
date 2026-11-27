#!/usr/bin/env bash
# =============================================================================
# bt-audio-guard.sh — 蓝牙耳机 A2DP 卡顿自动看护（用户级 · 零 sudo）
# -----------------------------------------------------------------------------
# 症状：耳机（A2DP）偶发卡顿/掉音（kernel: "ACL/SCO packet for unknown
#       connection handle" + wireplumber: "Missing completion reports"）。
# 解法：bluez#2553 —— 主机侧主动 disconnect + connect（只重连这一个耳机）。
#
# 设计原则（改动请保持）：
#   1) 只碰 HEAD_MAC 这一个设备；其他蓝牙设备 / 内放 / WiFi / 网络一律不碰。
#   2) 被动触发：仅当出现"故障特征"时才动作，绝不主动瞎重连。
#   3) 首选轻量修复（bluetoothctl 重连），默认不碰驱动。
#   4) 双重确认 + 冷却 + 手动让路，防抖、不跟用户抢。
#   5) 全程用户级，无 root 依赖；重绑驱动为可选且默认关闭。
#
# 用法：
#   bt-audio-guard.sh                 # 常驻守护（systemd 调用）
#   bt-audio-guard.sh --once          # 只跑一次检查（测试）
#   bt-audio-guard.sh --status        # 打印当前状态
#   bt-audio-guard.sh --dry-run       # 常驻，但只记录不动作（测试）
#
# 可用环境变量覆盖：BT_GUARD_MAC / LOOKBACK / COOLDOWN / INTERVAL / DRY_RUN /
#                  ESCALATE / ESCALATE_AFTER / REBIND_CMD
# =============================================================================
set -uo pipefail

# ---------- 配置 ----------
# 没有默认设备：请通过 BT_GUARD_MAC 指定（install.sh 会自动写入）
HEAD_MAC="${BT_GUARD_MAC:-AA:BB:CC:DD:EE:FF}"
LOOKBACK="${BT_GUARD_LOOKBACK:-90}"          # 秒：认定"新鲜故障"的窗口
COOLDOWN="${BT_GUARD_COOLDOWN:-300}"         # 秒：两次自愈的最小间隔
INTERVAL="${BT_GUARD_INTERVAL:-15}"          # 秒：轮询间隔
STRIKES_NEEDED="${BT_GUARD_STRIKES:-2}"      # 连续命中几次故障才动手（防误触）
DRY_RUN="${BT_GUARD_DRY_RUN:-0}"             # 1 = 只记录不动作
ESCALATE_REBIND="${BT_GUARD_ESCALATE:-0}"    # 1 = 轻量修复连续失败后尝试重绑（需预置 sudo 免密）
ESCALATE_AFTER="${BT_GUARD_ESCALATE_AFTER:-3}"
REBIND_CMD="${BT_GUARD_REBIND_CMD:-/usr/local/bin/bt-rebind.sh}"

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"
LOG="${BT_GUARD_LOG:-$STATE_DIR/bt-audio-guard.log}"
LOCK="${BT_GUARD_LOCK:-$STATE_DIR/bt-audio-guard.lock}"

mkdir -p "$STATE_DIR"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >>"$LOG"; }

# ---------- 探测 ----------
head_connected() {
  bluetoothctl info "$HEAD_MAC" 2>/dev/null | grep -q 'Connected: yes'
}
head_paired() {
  bluetoothctl info "$HEAD_MAC" 2>/dev/null | grep -q 'Paired: yes'
}
# 故障特征 A：内核连接句柄失步（本次实锤先兆）
fault_kernel() {
  journalctl -k --since "-${LOOKBACK}s" --no-pager 2>/dev/null \
    | grep -qiE 'packet for unknown connection handle'
}
# 故障特征 B：PipeWire/WirePlumber 报音频流异常
fault_audio() {
  journalctl --user -u wireplumber --since "-${LOOKBACK}s" --no-pager 2>/dev/null \
    | grep -qiE 'Missing completion reports|Failure in Bluetooth audio transport|terminated unexpectedly'
}
fault_present() { fault_kernel || fault_audio; }

# ---------- 修复动作（轻量，仅此一个设备）----------
do_reconnect() {
  log "执行轻量修复：主机侧 disconnect → connect $HEAD_MAC"
  bluetoothctl disconnect "$HEAD_MAC" >/dev/null 2>&1
  sleep 3
  bluetoothctl connect "$HEAD_MAC" >/dev/null 2>&1
  sleep 2
  if head_connected; then
    log "轻量修复成功：$HEAD_MAC 已回连"
    return 0
  fi
  log "轻量修复后未回连：$HEAD_MAC"
  return 1
}

# ---------- 状态 ----------
print_status() {
  echo "MAC            : $HEAD_MAC"
  echo "已连接         : $(head_connected && echo yes || echo no)"
  echo "已配对         : $(head_paired && echo yes || echo no)"
  echo "内核故障特征   : $(fault_kernel && echo yes || echo no)"
  echo "音频故障特征   : $(fault_audio && echo yes || echo no)"
  echo "DRY_RUN        : $DRY_RUN"
  echo "日志           : $LOG"
  [ -f "$LOG" ] && { echo "--- 最近 10 行 ---"; tail -n 10 "$LOG"; }
}

# ---------- 单次检查 ----------
# 返回：0 = 本次刚做了修复；1 = 无需动作
check_once() {
  local strikes="$1"
  if ! head_connected; then
    return 1  # 未连接：不动作（等它自己回来 / 用户处理）
  fi
  if ! fault_present; then
    return 1
  fi
  if [ "$strikes" -lt "$STRIKES_NEEDED" ]; then
    log "故障特征命中（$strikes/$STRIKES_NEEDED）… 等下一轮确认"
    return 1
  fi
  if ! head_paired; then
    log "让路：设备未处于已配对状态（疑似手动操作），跳过"
    return 1
  fi
  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] 命中故障特征，本应执行 disconnect+connect $HEAD_MAC（未动作）"
    return 0
  fi
  do_reconnect && return 0 || return 0
}

# ---------- 主循环 ----------
run_daemon() {
  exec 9>"$LOCK"
  if ! flock -n 9; then
    log "已有实例在跑（锁占用），本次退出"
    exit 0
  fi
  log "启动 pid=$$ | MAC=$HEAD_MAC lookback=${LOOKBACK}s cooldown=${COOLDOWN}s interval=${INTERVAL}s dry=$DRY_RUN escalate=$ESCALATE_REBIND"
  local last_fix=0 strikes=0 fails=0 now
  while :; do
    now=$(date +%s)
    if head_connected && fault_present; then
      strikes=$((strikes + 1))
    else
      strikes=0
    fi

    if [ "$strikes" -ge "$STRIKES_NEEDED" ] && head_connected && fault_present \
       && head_paired && [ $(( now - last_fix )) -ge "$COOLDOWN" ]; then
      if [ "$DRY_RUN" = "1" ]; then
        log "[dry-run] 命中故障特征，本应 disconnect+connect $HEAD_MAC"
        last_fix=$now; strikes=0
      else
        if do_reconnect; then
          fails=0
        else
          fails=$((fails + 1))
          if [ "$ESCALATE_REBIND" = "1" ] && [ "$fails" -ge "$ESCALATE_AFTER" ] && [ -x "$REBIND_CMD" ]; then
            log "轻量修复连续失败 $fails 次，升级：尝试重绑驱动（$REBIND_CMD）"
            if sudo -n "$REBIND_CMD" >/dev/null 2>&1; then
              log "重绑完成（副作用：其它蓝牙设备会闪断几秒）"
              sleep 5; bluetoothctl connect "$HEAD_MAC" >/dev/null 2>&1 || true
            else
              log "重绑失败（缺 sudo 免密？）——跳过"
            fi
            fails=0
          fi
        fi
        last_fix=$now; strikes=0
      fi
    fi
    sleep "$INTERVAL"
  done
}

# ---------- 入口 ----------
case "${1:-}" in
  --once)   strikes=1; head_connected && fault_present && strikes=$STRIKES_NEEDED; check_once "$strikes"; exit 0 ;;
  --status) print_status; exit 0 ;;
  --dry-run) DRY_RUN=1; run_daemon ;;
  ""|--daemon) run_daemon ;;
  *) echo "未知参数：$1"; exit 2 ;;
esac
