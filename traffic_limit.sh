#!/bin/bash
#=============================================================================
# 月度流量限制脚本（按阿里云「主流量」计费口径）
#
# 计费口径说明：
#   - 共享带宽 / Anycast EIP / 全球加速 属于「按主流量计费」：
#     每个计费周期(小时)取 入方向(rx) 与 出方向(tx) 中较大者累加计费。
#   - 普通 ECS / EIP 属于「按出向流量计费」：只计出方向。
#   本脚本默认按「主流量 = max(rx, tx)」判定，兼容共享带宽场景；
#   若你的实例是按出向计费，把 BILL_MODE 改为 "tx" 即回到单向口径。
#
# 逻辑：
#   1. 用 vnstat 读取网卡当月实际 rx / tx；
#   2. 按 BILL_MODE 计算计费流量（max 或 tx）；
#   3. 达到告警阈值(默认占上限90%)写日志告警；
#   4. 达到上限时用 iptables 丢弃流量（默认出入双向，始终放行 SSH），实现断流；
#   5. 跨月自愈：比对 /var/run/traffic_limit_month，跨月自动清理断流规则。
#
# 目标系统：CentOS 7/8/9、Rocky、Ubuntu 18/20/22/24
# 依赖：vnstat、iptables
#=============================================================================

#------------------------- 可配置项 -------------------------
IFACE="ens3"                 # 网卡名（ip -o link show 查看）
MONTHLY_LIMIT_GB=185         # 月度计费流量上限(GB)，免费额度200GB，留15GB余量
WARN_PERCENT=90              # 达到该百分比(占上限)时告警，未断流
BILL_MODE="max"              # 计费口径：max=主流量(共享带宽/GA/Anycast)  tx=仅出向(ECS/EIP)
BLOCK_INBOUND=1              # 1=断流时同时拦入向(更彻底) 0=只拦出向
SSH_PORT=22                  # 断流时始终放行的管理端口，避免锁死

NOTIFY_CMD=""                # 可选：告警命令（钉钉/企业微信机器人）
# 示例：
# NOTIFY_CMD="curl -s 'https://oapi.dingtalk.com/robot/send?access_token=TOKEN' \
#   -H 'Content-Type: application/json' \
#   -d '{\"msgtype\":\"text\",\"text\":{\"content\":\"MSG\"}}'"

STATE_FILE="/var/run/traffic_limit_state"   # 断流状态标记
MONTH_FILE="/var/run/traffic_limit_month"   # 上次运行所属月份（跨月自愈）
LOG_FILE="/var/log/traffic_limit.log"

OUT_CHAIN="TRAFFIC_OUT_LIMIT"               # 出向跳转链
OUT_BLOCK="TRAFFIC_OUT_BLOCK"
IN_CHAIN="TRAFFIC_IN_LIMIT"                 # 入向跳转链
IN_BLOCK="TRAFFIC_IN_BLOCK"

log() { echo "$(date '+%F %T') $*" >> "$LOG_FILE"; }

#------------------------- 读取当月 rx / tx (MB) -------------------------
# vnstat --oneline 字段（vnstat 2.x，分号分隔，流量字段形如"值 单位"）：
#  1=版本 2=网卡 3=日期 4=今日rx 5=今日tx 6=今日total 7=今日速率
#  8=月份 9=本月rx 10=本月tx 11=本月total 12=平均速率
#  13=预估rx 14=预估tx 15=预估total
# 注意：必须取 9/10 的"实际值"；13/14 是预估月末值，不可用于限额判定。
ONELINE=$(vnstat -m -i "$IFACE" --oneline 2>/dev/null)
if [ -z "$ONELINE" ]; then
    log "WARN: 无法从 vnstat 读取当月数据，脚本退出（不执行断流，避免误伤）"
    exit 0
fi

RX_FIELD=$(echo "$ONELINE" | awk -F';' '{print $9}')
TX_FIELD=$(echo "$ONELINE" | awk -F';' '{print $10}')
RX_STR=$(echo "$RX_FIELD" | awk '{print $1}')
RX_UNIT=$(echo "$RX_FIELD" | awk '{print $2}')
TX_STR=$(echo "$TX_FIELD" | awk '{print $1}')
TX_UNIT=$(echo "$TX_FIELD" | awk '{print $2}')

# 单位校验，异常则安全退出，避免误断流
case "$RX_UNIT" in TiB|GiB|MiB|KiB|B) : ;; *) log "WARN: vnstat 解析异常(RX=$RX_FIELD)，退出"; exit 0 ;; esac
case "$TX_UNIT" in TiB|GiB|MiB|KiB|B) : ;; *) log "WARN: vnstat 解析异常(TX=$TX_FIELD)，退出"; exit 0 ;; esac

to_mb() {
    local v="$1" u="$2"
    case "$u" in
        TiB) awk "BEGIN{printf \"%.2f\", $v*1024*1024}" ;;
        GiB) awk "BEGIN{printf \"%.2f\", $v*1024}" ;;
        MiB) awk "BEGIN{printf \"%.2f\", $v}" ;;
        KiB) awk "BEGIN{printf \"%.2f\", $v/1024}" ;;
        B)   awk "BEGIN{printf \"%.2f\", $v/1024/1024}" ;;
        *)   echo 0 ;;
    esac
}

RX_MB=$(to_mb "$RX_STR" "$RX_UNIT")
TX_MB=$(to_mb "$TX_STR" "$TX_UNIT")

# 换算为十进制 GB（阿里云计费按 GB=10^9 字节；vnstat 输出是二进制 MiB/GiB）
# 1 MiB = 1048576 字节 → GB = MiB × 1048576 / 1e9 = MiB × 0.001048576
GB_FACTOR=0.001048576
RX_GB=$(awk "BEGIN{printf \"%.2f\", $RX_MB*$GB_FACTOR}")
TX_GB=$(awk "BEGIN{printf \"%.2f\", $TX_MB*$GB_FACTOR}")

# 按计费口径取判定值
if [ "$BILL_MODE" = "tx" ]; then
    BILL_GB="$TX_GB"
    BILL_DESC="出向流量"
else
    BILL_GB=$(awk "BEGIN{printf \"%.2f\", ($RX_GB>$TX_GB)?$RX_GB:$TX_GB}")
    BILL_DESC="主流量"
fi

WARN_GB=$(awk "BEGIN{printf \"%.2f\", $MONTHLY_LIMIT_GB*$WARN_PERCENT/100}")

#------------------------- 跨月自愈 -------------------------
# 无论每月1号00:01是否在线，只要脚本下次运行发现月份变化，即清理上月断流规则。
CUR_MONTH=$(date '+%Y-%m')
LAST_MONTH=""
[ -f "$MONTH_FILE" ] && LAST_MONTH=$(cat "$MONTH_FILE")

if [ "$LAST_MONTH" != "$CUR_MONTH" ]; then
    if iptables -C OUTPUT -j "$OUT_CHAIN" 2>/dev/null || iptables -C INPUT -j "$IN_CHAIN" 2>/dev/null; then
        iptables -D OUTPUT -j "$OUT_CHAIN" 2>/dev/null
        iptables -D INPUT -j "$IN_CHAIN" 2>/dev/null
        iptables -F "$OUT_CHAIN" 2>/dev/null
        iptables -F "$OUT_BLOCK" 2>/dev/null
        iptables -X "$OUT_CHAIN" 2>/dev/null
        iptables -X "$OUT_BLOCK" 2>/dev/null
        iptables -F "$IN_CHAIN" 2>/dev/null
        iptables -F "$IN_BLOCK" 2>/dev/null
        iptables -X "$IN_CHAIN" 2>/dev/null
        iptables -X "$IN_BLOCK" 2>/dev/null
        log "NEWMONTH: 跨月($LAST_MONTH -> $CUR_MONTH)，已清理上月断流规则"
    fi
    rm -f "$STATE_FILE"
    echo "$CUR_MONTH" > "$MONTH_FILE"
fi

#------------------------- 断流 / 恢复 -------------------------
apply_block() {
    # 出向：放行 SSH，其余丢弃
    iptables -N "$OUT_CHAIN" 2>/dev/null
    iptables -F "$OUT_CHAIN"
    iptables -N "$OUT_BLOCK" 2>/dev/null
    iptables -F "$OUT_BLOCK"
    iptables -A "$OUT_BLOCK" -o "$IFACE" -p tcp --dport "$SSH_PORT" -j RETURN
    iptables -A "$OUT_BLOCK" -o "$IFACE" -p tcp --sport "$SSH_PORT" -j RETURN
    iptables -A "$OUT_BLOCK" -o "$IFACE" -j DROP
    iptables -C OUTPUT -j "$OUT_CHAIN" 2>/dev/null || iptables -I OUTPUT 1 -j "$OUT_CHAIN"
    iptables -C "$OUT_CHAIN" -j "$OUT_BLOCK" 2>/dev/null || iptables -A "$OUT_CHAIN" -j "$OUT_BLOCK"

    # 入向：放行 SSH，其余丢弃（仅当 BLOCK_INBOUND=1）
    if [ "$BLOCK_INBOUND" -eq 1 ]; then
        iptables -N "$IN_CHAIN" 2>/dev/null
        iptables -F "$IN_CHAIN"
        iptables -N "$IN_BLOCK" 2>/dev/null
        iptables -F "$IN_BLOCK"
        iptables -A "$IN_BLOCK" -i "$IFACE" -p tcp --dport "$SSH_PORT" -j RETURN
        iptables -A "$IN_BLOCK" -i "$IFACE" -j DROP
        iptables -C INPUT -j "$IN_CHAIN" 2>/dev/null || iptables -I INPUT 1 -j "$IN_CHAIN"
        iptables -C "$IN_CHAIN" -j "$IN_BLOCK" 2>/dev/null || iptables -A "$IN_CHAIN" -j "$IN_BLOCK"
    fi
}

remove_block() {
    iptables -D OUTPUT -j "$OUT_CHAIN" 2>/dev/null
    iptables -D INPUT -j "$IN_CHAIN" 2>/dev/null
    iptables -F "$OUT_CHAIN" 2>/dev/null
    iptables -F "$OUT_BLOCK" 2>/dev/null
    iptables -X "$OUT_CHAIN" 2>/dev/null
    iptables -X "$OUT_BLOCK" 2>/dev/null
    iptables -F "$IN_CHAIN" 2>/dev/null
    iptables -F "$IN_BLOCK" 2>/dev/null
    iptables -X "$IN_CHAIN" 2>/dev/null
    iptables -X "$IN_BLOCK" 2>/dev/null
    rm -f "$STATE_FILE"
}

BLOCKED=0
[ -f "$STATE_FILE" ] && BLOCKED=1

if awk "BEGIN{exit !($BILL_GB >= $MONTHLY_LIMIT_GB)}"; then
    if [ "$BLOCKED" -eq 0 ]; then
        apply_block
        echo 1 > "$STATE_FILE"
        log "LIMIT: 当月${BILL_DESC} ${BILL_GB}GB (rx=${RX_GB}GB tx=${TX_GB}GB) 已达上限 ${MONTHLY_LIMIT_GB}GB，已断流(放行SSH $SSH_PORT)"
        [ -n "$NOTIFY_CMD" ] && eval "$NOTIFY_CMD" 2>/dev/null
    fi
else
    if [ "$BLOCKED" -eq 1 ]; then
        remove_block
        log "RESTORE: 流量限制已解除（当月${BILL_DESC} ${BILL_GB}GB）"
        [ -n "$NOTIFY_CMD" ] && eval "$NOTIFY_CMD" 2>/dev/null
    fi
    if awk "BEGIN{exit !($BILL_GB >= $WARN_GB)}"; then
        log "WARN: 当月${BILL_DESC} ${BILL_GB}GB，已达上限 ${MONTHLY_LIMIT_GB}GB 的 ${WARN_PERCENT}%"
        [ -n "$NOTIFY_CMD" ] && eval "$NOTIFY_CMD" 2>/dev/null
    fi
fi

exit 0
