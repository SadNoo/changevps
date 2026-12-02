#!/usr/bin/env bash
# ============================================================
#  Lightsail 自动换 IP 监控
#  - 持续 ping 检测，连续超时达到阈值就调用 API 换 IP
#  - 安装时输入令牌，之后可在菜单里随时更换
#  一键安装: bash <(curl -fsSL https://raw.githubusercontent.com/SadNoo/changevps/main/lightsail-api/lsip.sh)
#         sudo lsip                         (安装后打开菜单)
#         sudo lsip install|token|params|status|log|change|update|uninstall
# ============================================================
set -u

BIN=/usr/local/bin/lsip
RAW_URL='https://raw.githubusercontent.com/SadNoo/changevps/main/lightsail-api/lsip.sh'
SERVICE_NAME=lsip-monitor
SERVICE_FILE=/etc/systemd/system/${SERVICE_NAME}.service
CONF=${LSIP_CONF:-/etc/lsip-monitor/config}
STATE_DIR=${LSIP_STATE_DIR:-/var/lib/lsip-monitor}
LOG=${LSIP_LOG:-/var/log/lsip-monitor.log}

# ---------- 默认参数（会被配置文件覆盖） ----------
BASE='https://lala.gg/modules/addons/lightsailIpChange/api.php'
TOKEN=''
PING_HOST='baidu.com'   # 检测目标
PING_TIMEOUT=2          # 单次 ping 等待秒数，超过算超时
CHECK_INTERVAL=2        # 两次 ping 之间间隔秒数
FAIL_THRESHOLD=3        # 连续超时几次才换 IP（1 = 一超时就换）
COOLDOWN=180            # 换完 IP 后等待多少秒再恢复检测
POLL_TIMEOUT=900        # 等待任务完成的最长秒数

load_conf() { [ -f "$CONF" ] && . "$CONF"; return 0; }

save_conf() {
    mkdir -p "$(dirname "$CONF")"
    (
        umask 077
        {
            echo "# lsip-monitor 配置（由脚本生成，可用 lsip 菜单修改）"
            printf 'TOKEN=%q\n' "$TOKEN"
            printf 'BASE=%q\n' "$BASE"
            printf 'PING_HOST=%q\n' "$PING_HOST"
            printf 'PING_TIMEOUT=%q\n' "$PING_TIMEOUT"
            printf 'CHECK_INTERVAL=%q\n' "$CHECK_INTERVAL"
            printf 'FAIL_THRESHOLD=%q\n' "$FAIL_THRESHOLD"
            printf 'COOLDOWN=%q\n' "$COOLDOWN"
            printf 'POLL_TIMEOUT=%q\n' "$POLL_TIMEOUT"
        } > "$CONF.tmp" && mv -f "$CONF.tmp" "$CONF"
    )
    chmod 600 "$CONF"
}

log() {
    local m="[$(date '+%F %T')] $*"
    [ -t 1 ] && echo "$m"
    mkdir -p "$(dirname "$LOG")" 2>/dev/null
    if [ "$(stat -c%s "$LOG" 2>/dev/null || echo 0)" -gt 2097152 ]; then
        mv -f "$LOG" "$LOG.1"
    fi
    echo "$m" >> "$LOG" 2>/dev/null
}

mask() { local t=$1; [ ${#t} -le 10 ] && echo '****' || echo "${t:0:9}****${t: -4}"; }

gen_key() { openssl rand -hex 16 2>/dev/null || od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; }

ping_ok() { ping -c 1 -W "$PING_TIMEOUT" "$PING_HOST" >/dev/null 2>&1; }

# 连续 3 次中有 1 次通就算网络正常
net_ok_now() { local i; for i in 1 2 3; do ping_ok && return 0; sleep 1; done; return 1; }

# 在 JSON 任意层级里找第一个存在的字段：json_field "$json" key1 key2 ...
json_field() {
    local json=$1 k v; shift
    for k in "$@"; do
        if command -v jq >/dev/null 2>&1; then
            v=$(jq -r --arg k "$k" '[.. | objects | .[$k]? | select(. != null)] | first // empty' <<<"$json" 2>/dev/null)
        else
            v=$(grep -o "\"$k\"[[:space:]]*:[[:space:]]*\"\?[^\",}]*" <<<"$json" | head -1 |
                sed -E 's/^"[^"]*"[[:space:]]*:[[:space:]]*"?//')
        fi
        [ -n "$v" ] && { echo "$v"; return 0; }
    done
    return 1
}

parse_retry_after() {
    local v=$1 t d
    if [[ $v =~ ^[0-9]+$ ]]; then echo "$v"; return; fi
    if [ -n "$v" ] && t=$(date -d "$v" +%s 2>/dev/null); then
        d=$(( t - $(date +%s) )); (( d < 1 )) && d=1; echo "$d"; return
    fi
    echo 60
}

# 发请求：设置 HTTP_CODE / HTTP_BODY / HTTP_RETRY_AFTER，返回 curl 退出码
# 令牌通过进程替换传给 curl，不会出现在 ps 命令行里
http() {
    local hdr body rc
    hdr=$(mktemp); body=$(mktemp)
    HTTP_CODE=$(curl -sS --connect-timeout 10 -m 30 -D "$hdr" -o "$body" -w '%{http_code}' \
        -H @<(printf 'Authorization: Bearer %s\n' "$TOKEN") "$@" 2>>"$LOG")
    rc=$?
    HTTP_BODY=$(cat "$body")
    HTTP_RETRY_AFTER=$(grep -i '^retry-after:' "$hdr" | tail -1 | cut -d: -f2- | tr -d ' \r')
    rm -f "$hdr" "$body"
    return $rc
}

# ---------- 换 IP 核心流程 ----------
# 返回: 0 成功 / 1 失败 / 2 网络已恢复而取消 / 3 令牌无效
submit_job() {
    local key tries=0 wait
    key=$(cat "$STATE_DIR/pending_key" 2>/dev/null)
    if [ -z "$key" ]; then key=$(gen_key); echo "$key" > "$STATE_DIR/pending_key"; fi
    while :; do
        tries=$((tries + 1))
        log "提交换 IP 请求（幂等键 ${key:0:8}…，第 $tries 次）"
        if ! http -X POST "$BASE" -H "Idempotency-Key: $key" \
                -H 'Content-Type: application/json' --data '{"acknowledge_downtime":true}'; then
            if (( tries >= 30 )); then log "连续 30 次请求失败，本轮放弃（幂等键保留，下轮复用）"; return 1; fi
            log "请求超时/失败，保留原幂等键，10 秒后重试"
            sleep 10; continue
        fi
        case $HTTP_CODE in
            2??)
                JOB_ID=$(json_field "$HTTP_BODY" job_id task_id jobId taskId id)
                if [ -z "$JOB_ID" ]; then
                    log "提交成功但无法解析任务号，原始返回: $HTTP_BODY"
                    rm -f "$STATE_DIR/pending_key"; return 1
                fi
                echo "$JOB_ID" > "$STATE_DIR/pending_job"
                log "已提交，任务号: $JOB_ID"
                return 0 ;;
            429)
                wait=$(parse_retry_after "$HTTP_RETRY_AFTER")
                log "429 冷却中，按 Retry-After 等待 $wait 秒"
                sleep "$wait"
                # 429 表示没有受理，换一个新幂等键重新提交
                key=$(gen_key); echo "$key" > "$STATE_DIR/pending_key"
                if net_ok_now; then
                    log "等待期间网络已恢复，取消本次换 IP"
                    rm -f "$STATE_DIR/pending_key"; return 2
                fi ;;
            401|403)
                log "令牌无效或无权限（HTTP $HTTP_CODE）: $HTTP_BODY —— 请运行 sudo lsip 更换令牌"
                rm -f "$STATE_DIR/pending_key"; return 3 ;;
            5??)
                log "服务端错误 HTTP $HTTP_CODE，30 秒后用原幂等键重试: $HTTP_BODY"
                sleep 30 ;;
            *)
                log "请求被拒绝 HTTP $HTTP_CODE: $HTTP_BODY"
                rm -f "$STATE_DIR/pending_key"; return 1 ;;
        esac
    done
}

clear_job() { rm -f "$STATE_DIR/pending_key" "$STATE_DIR/pending_job"; }

poll_job() {
    local start status last='' ip offline=0 wait
    start=$(date +%s)
    log "开始查询任务 $JOB_ID 的结果"
    while :; do
        if (( $(date +%s) - start > POLL_TIMEOUT )); then
            log "等待任务超过 $POLL_TIMEOUT 秒仍未完成，本轮放弃"; clear_job; return 1
        fi
        if http -G "$BASE" --data-urlencode "id=$JOB_ID"; then
            offline=0
            case $HTTP_CODE in
                2??)
                    status=$(json_field "$HTTP_BODY" status state)
                    case ${status,,} in
                        completed)
                            ip=$(json_field "$HTTP_BODY" new_ipv4)
                            log "✅ 换 IP 完成，新 IP: ${ip:-（返回中没有 new_ipv4）}"
                            echo "$(date '+%F %T')  ${ip:-unknown}  job=$JOB_ID" >> "$STATE_DIR/history"
                            clear_job; return 0 ;;
                        failed|failure|error|cancelled|canceled|rejected|expired)
                            log "❌ 任务失败（$status），原始返回: $HTTP_BODY"; clear_job; return 1 ;;
                        *)
                            [ "$status" != "$last" ] && log "任务状态: ${status:-未知}（原始返回: $HTTP_BODY）"
                            last=$status ;;
                    esac ;;
                429)
                    wait=$(parse_retry_after "$HTTP_RETRY_AFTER"); log "查询被限流，等待 $wait 秒"; sleep "$wait"; continue ;;
                401|403)
                    log "查询时令牌无效（HTTP $HTTP_CODE）: $HTTP_BODY"; clear_job; return 3 ;;
                404)
                    log "任务不存在（HTTP 404）: $HTTP_BODY"; clear_job; return 1 ;;
                *)
                    log "查询返回 HTTP $HTTP_CODE: $HTTP_BODY" ;;
            esac
        else
            (( offline == 0 )) && log "查询请求失败（换 IP 过程中短暂断网属正常），继续等待…"
            offline=1
        fi
        sleep 5
    done
}

do_change() {
    mkdir -p "$STATE_DIR"
    JOB_ID=$(cat "$STATE_DIR/pending_job" 2>/dev/null)
    if [ -n "$JOB_ID" ]; then
        log "发现未完成的任务 $JOB_ID，继续查询"
    else
        submit_job || return $?
    fi
    poll_job
}

# 加锁，防止后台服务和手动操作同时换 IP
change_ip_locked() {
    mkdir -p "$STATE_DIR"
    (
        flock -n 9 || { log "已有换 IP 任务在进行，跳过"; exit 1; }
        do_change
    ) 9>"$STATE_DIR/lock"
}

run_monitor() {
    load_conf
    if [ -z "$TOKEN" ]; then log "未设置令牌，请运行 sudo lsip 安装/更换令牌"; exit 1; fi
    mkdir -p "$STATE_DIR"
    log "监控启动：ping $PING_HOST，连续 $FAIL_THRESHOLD 次超时即自动换 IP"
    [ -s "$STATE_DIR/pending_job" ] && change_ip_locked
    local fails=0 rc
    while :; do
        if ping_ok; then
            (( fails > 0 )) && log "网络恢复（之前连续超时 $fails 次）"
            fails=0
        else
            fails=$((fails + 1))
            log "ping $PING_HOST 超时（$fails/$FAIL_THRESHOLD）"
            if (( fails >= FAIL_THRESHOLD )); then
                change_ip_locked; rc=$?
                fails=0
                if (( rc == 3 )); then
                    log "令牌无效，10 分钟后再试"; sleep 600
                elif (( rc != 2 )); then
                    log "冷却 $COOLDOWN 秒后恢复检测"; sleep "$COOLDOWN"
                fi
                continue
            fi
        fi
        sleep "$CHECK_INTERVAL"
    done
}

# ---------- 交互部分 ----------
need_root() { [ "$(id -u)" -eq 0 ] || { echo "请用 root 运行：sudo $0 $*"; exit 1; }; }

pkg_install() {
    if command -v apt-get >/dev/null; then apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
    elif command -v dnf >/dev/null; then dnf install -y -q "$@"
    elif command -v yum >/dev/null; then yum install -y -q "$@"
    else echo "无法自动安装依赖，请手动安装: $*"; return 1; fi
}

install_deps() {
    local miss=()
    command -v curl  >/dev/null || miss+=(curl)
    command -v jq    >/dev/null || miss+=(jq)
    command -v flock >/dev/null || miss+=(util-linux)
    if ! command -v ping >/dev/null; then
        if command -v apt-get >/dev/null; then miss+=(iputils-ping); else miss+=(iputils); fi
    fi
    if (( ${#miss[@]} )); then echo "安装依赖: ${miss[*]}"; pkg_install "${miss[@]}"; fi
}

ask_token() {
    local t c
    while :; do
        read -rsp "请输入令牌（以 lsip_ 开头，输入时不显示）: " t </dev/tty; echo
        t=$(echo "$t" | tr -d '[:space:]')
        [ -z "$t" ] && { echo "令牌不能为空"; continue; }
        if [[ $t != lsip_* ]]; then
            read -rp "该令牌不是 lsip_ 开头，确定使用吗？[y/N] " c </dev/tty
            [[ $c =~ ^[Yy]$ ]] || continue
        fi
        TOKEN=$t; return 0
    done
}

# 用一个不存在的任务号查询，只看令牌是否被认可（不会触发换 IP）
check_token() {
    echo -n "校验令牌… "
    if ! http -G "$BASE" --data-urlencode "id=0"; then echo "无法连接 API（稍后服务会自动重试）"; return; fi
    case $HTTP_CODE in
        401|403) echo "⚠️  服务器拒绝了这个令牌（HTTP $HTTP_CODE），请确认后用菜单「更换令牌」重新输入" ;;
        *) echo "令牌已被接受（HTTP $HTTP_CODE）" ;;
    esac
}

write_service() {
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Lightsail auto IP change monitor
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$BIN run
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}

restart_service() { systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null && systemctl restart "$SERVICE_NAME"; }

cmd_install() {
    need_root install
    install_deps
    local self; self=$(readlink -f "$0" 2>/dev/null)
    if [ "$self" != "$BIN" ]; then
        # 本地文件运行就直接复制；通过 bash <(curl ...) 运行时从 GitHub 下载一份
        if [ -f "$self" ] && grep -q 'lsip-monitor' "$self" 2>/dev/null; then
            cp -f "$self" "$BIN"
        else
            curl -fsSL "$RAW_URL" -o "$BIN.tmp" && mv -f "$BIN.tmp" "$BIN" || { echo "下载脚本失败"; exit 1; }
        fi
        chmod 755 "$BIN"
    fi
    load_conf
    if [ -n "$TOKEN" ]; then
        local c; read -rp "已有令牌 $(mask "$TOKEN")，是否重新输入？[y/N] " c </dev/tty
        [[ $c =~ ^[Yy]$ ]] && ask_token
    else
        ask_token
    fi
    save_conf
    check_token
    write_service
    systemctl enable --now "$SERVICE_NAME" >/dev/null 2>&1
    systemctl restart "$SERVICE_NAME"
    echo
    echo "✅ 安装完成，已设置开机自启。"
    echo "   检测: ping $PING_HOST，连续 $FAIL_THRESHOLD 次超时（每次 ${PING_TIMEOUT}s）自动换 IP"
    echo "   以后输入  sudo lsip  打开管理菜单（更换令牌 / 查看日志 / 手动换 IP 等）"
}

cmd_token() {
    need_root token
    load_conf
    [ -n "$TOKEN" ] && echo "当前令牌: $(mask "$TOKEN")"
    ask_token
    save_conf
    check_token
    restart_service && echo "已重启监控服务，新令牌生效。"
    echo "✅ 令牌已更换"
}

ask_num() {  # ask_num 变量名 提示
    local v cur=${!1}
    while :; do
        read -rp "$2 [当前 $cur，回车不改]: " v </dev/tty
        [ -z "$v" ] && return
        [[ $v =~ ^[0-9]+$ ]] && (( v > 0 )) && { printf -v "$1" '%s' "$v"; return; }
        echo "请输入正整数"
    done
}

cmd_params() {
    need_root params
    load_conf
    local v
    read -rp "检测目标 [当前 $PING_HOST，回车不改]: " v </dev/tty; [ -n "$v" ] && PING_HOST=$v
    ask_num FAIL_THRESHOLD "连续超时几次后换 IP（1=一超时立刻换）"
    ask_num PING_TIMEOUT   "单次 ping 超时秒数"
    ask_num CHECK_INTERVAL "检测间隔秒数"
    ask_num COOLDOWN       "换 IP 后冷却秒数"
    save_conf
    restart_service && echo "已重启监控服务。"
    echo "✅ 参数已保存"
}

cmd_status() {
    load_conf
    echo "服务状态: $(systemctl is-active "$SERVICE_NAME" 2>/dev/null)  开机自启: $(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null)"
    echo "令牌:     ${TOKEN:+$(mask "$TOKEN")}${TOKEN:-未设置}"
    echo "检测:     ping $PING_HOST，超时 ${PING_TIMEOUT}s，间隔 ${CHECK_INTERVAL}s，连续 $FAIL_THRESHOLD 次超时换 IP，冷却 ${COOLDOWN}s"
    [ -s "$STATE_DIR/pending_job" ] && echo "进行中任务: $(cat "$STATE_DIR/pending_job")"
    if [ -s "$STATE_DIR/history" ]; then echo "最近换 IP 记录:"; tail -n 5 "$STATE_DIR/history" | sed 's/^/  /'; fi
}

cmd_log() { [ -f "$LOG" ] && tail -n 50 "$LOG" || echo "暂无日志"; echo; echo "实时查看: tail -f $LOG"; }

cmd_change() {
    need_root change
    load_conf
    [ -z "$TOKEN" ] && { echo "还没有设置令牌"; exit 1; }
    if [ "${1:-}" != "-y" ]; then
        local c; read -rp "换 IP 期间服务器会短暂断网，确定立即换 IP？[y/N] " c </dev/tty
        [[ $c =~ ^[Yy]$ ]] || return
    fi
    change_ip_locked
}

cmd_update() {
    need_root update
    curl -fsSL "$RAW_URL" -o "$BIN.tmp" && bash -n "$BIN.tmp" || { rm -f "$BIN.tmp"; echo "下载失败"; return 1; }
    mv -f "$BIN.tmp" "$BIN"; chmod 755 "$BIN"
    restart_service
    echo "✅ 已更新到最新版本（令牌和参数保持不变）"
    exec "$BIN"
}

cmd_uninstall() {
    need_root uninstall
    local c; read -rp "确定卸载（删除服务、令牌和记录）？[y/N] " c </dev/tty
    [[ $c =~ ^[Yy]$ ]] || return
    systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1
    rm -f "$SERVICE_FILE"; systemctl daemon-reload
    rm -rf "$(dirname "$CONF")" "$STATE_DIR" "$LOG" "$LOG.1" "$BIN"
    echo "✅ 已卸载"
}

menu() {
    while :; do
        echo
        echo "====== Lightsail 自动换 IP ======"
        echo " 1) 安装 / 重新安装"
        echo " 2) 更换令牌"
        echo " 3) 修改检测参数"
        echo " 4) 查看状态"
        echo " 5) 查看日志"
        echo " 6) 立即手动换 IP"
        echo " 7) 更新脚本"
        echo " 8) 卸载"
        echo " 0) 退出"
        local n; read -rp "请选择: " n </dev/tty
        case $n in
            1) cmd_install ;; 2) cmd_token ;; 3) cmd_params ;; 4) cmd_status ;;
            5) cmd_log ;; 6) cmd_change ;; 7) cmd_update ;; 8) cmd_uninstall; exit 0 ;; 0) exit 0 ;;
            *) echo "无效选项" ;;
        esac
    done
}

case "${1:-}" in
    run)       run_monitor ;;
    install)   cmd_install ;;
    token)     cmd_token ;;
    params)    cmd_params ;;
    status)    cmd_status ;;
    log)       cmd_log ;;
    change)    shift; cmd_change "${1:-}" ;;
    update)    cmd_update ;;
    uninstall) cmd_uninstall ;;
    "")        if [ -f "$CONF" ]; then menu; else cmd_install; fi ;;
    *)         echo "用法: lsip [install|token|params|status|log|change|update|uninstall]"; exit 1 ;;
esac
