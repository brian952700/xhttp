#!/usr/bin/env bash
# VLESS + xHTTP + TLS 管理器。主要目标：Debian 12/13 + systemd。
# 安装：sudo install -m 0755 xy.sh /usr/local/bin/xy && sudo /usr/local/bin/xy
# 配置、证书和已有 Xray 的核心升级有回滚；系统软件包不属于此事务。
set -uo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077

CONFIG=/usr/local/etc/xray/config.json
XRAY_DIR=/usr/local/etc/xray
CERT_DIR=/etc/xray-cert
CERT=/etc/xray-cert/server.crt
KEY=/etc/xray-cert/server.key
DOMAIN_FILE=/etc/xray-cert/domain.txt
STAGE=/etc/xray-cert/staging
ACME_HOME=/etc/xray-cert/acme
SCRIPT=/usr/local/bin/xy
LOCK=/run/xy/manager.lock
STAMP=/run/xy/deployed.sha
DEPLOY_FILES=(/usr/local/bin/xray /usr/local/share/xray/{geoip,geosite}.dat
              "$CONFIG" "$CERT" "$KEY" "$DOMAIN_FILE")
INSTALL_URL=https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh
RELEASE_URL=https://api.github.com/repos/XTLS/Xray-core/releases/latest

# 非终端、NO_COLOR 或 TERM=dumb 时禁用颜色。
color_enabled() { [[ -t 1 && ! ${NO_COLOR+x} && ${TERM:-dumb} != dumb ]]; }
paint() {
    if [[ ${render_color:-} == yes ]] || color_enabled; then printf '\033[%sm%s\033[0m' "$1" "$2"
    else printf '%s' "$2"; fi
}
say() { printf '  %s\n' "$*"; }
success() { printf '\n  '; paint 32 "✓ $*"; printf '\n\n'; }
warn() { printf '\n  '; paint 33 "$*"; printf '\n\n'; }
error() { printf '\n  '; paint 31 "$*"; printf '\n\n'; }
die() { error "错误：$*" >&2; exit 1; }
prompt() {
    if color_enabled; then printf '\n  \033[33m%s\033[0m\n  › ' "$1"
    else printf '\n  %s\n  › ' "$1"; fi
}
hint() { printf '\n  '; paint 90 "$*"; printf '\n'; }
ask() { prompt "$2"; read -r "$1" || die '输入已结束。'; }
pause() {
    printf '\n  '; paint 90 '按 Enter 返回菜单…'
    read -r _ || exit 0
    printf '\n'
}
section() {
    local render_color=${render_color:-no} output
    if color_enabled; then render_color=yes; fi
    output=$(
        printf '\n  '; paint 36 "$*"
        printf '\n  '; paint 36 '────────────────────────────────'
    )
    printf '%s\n' "$output"
}
stage() {
    local render_color=no output
    if color_enabled; then render_color=yes; fi
    output=$(
        printf '\n  '; paint 36 '────────────────────────────────'
        printf '\n  '; paint 36 "[$1/$2] $3"
        if [[ ${show_install_output:-no} == yes ]]; then
            printf '  '; paint 36 "$(installation_bar "$(($1 - 1))" "$2")"
        fi
        if [[ -n ${4:-} ]]; then
            printf '\n  '; paint 90 "$4"
        fi
    )
    printf '%s\n\n' "$output"
}
field() {
    local gap='  '
    case $1 in
        用户名) gap='      ';;
        TLS) gap='         ';;
        监听端口|当前域名|目标域名|服务状态|域名证书) gap='    ';;
        'Xray 核心') gap='   ';;
    esac
    printf '  %s%s' "$1" "$gap"; paint "$3" "$2"; printf '\n'
}

installation_bar() {
    local completed=$1 total=$2 filled empty
    printf -v filled '%*s' "$completed" ''
    printf -v empty '%*s' "$((total - completed))" ''
    printf '[%s%s] 已完成 %d/%d' "${filled// /#}" "${empty// /-}" "$completed" "$total"
}

# 只包装外部命令，保留失败信息和退出码。
run_logged() (
    if [[ ${show_install_output:-no} == yes || ! -t 1 || ${XY_VERBOSE:-0} == 1 ]]; then
        "$@"; exit $?
    fi
    local output rc=0
    output=$(mktemp)
    trap 'rm -f -- "$output"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    "$@" >"$output" 2>&1 || rc=$?
    if (( rc != 0 )); then
        error "执行失败（退出码 $rc），详细输出：" >&2
        cat "$output" >&2
    fi
    exit "$rc"
)
show_menu() {
    local state domain='尚未配置' tone=33
    if [[ ! -f $CONFIG ]]; then
        state='配置未完成 · 请选择 1 重试'
    elif [[ ! -s $CONFIG ]]; then
        state='配置文件为空 · 请先恢复备份'
    elif [[ ! -s $DOMAIN_FILE ]]; then
        state='缺少域名记录 · 请先恢复 domain.txt'
    else
        state=$(systemctl is-active xray 2>/dev/null) || :
        case $state in
            active) state='运行中'; tone=32;;
            inactive) state='未运行'; tone=31;;
            failed) state='启动失败'; tone=31;;
            activating) state='正在启动';;
            *) state='未安装或状态未知';;
        esac
    fi
    if [[ -s $DOMAIN_FILE ]]; then
        domain=$(<"$DOMAIN_FILE")
        if ! domain_valid "$domain"; then domain='域名记录异常'; state='配置待检查'; tone=33; fi
    fi
    # Render first so the terminal receives the menu in one write.
    local render_color=no menu
    if color_enabled; then render_color=yes; fi
    menu=$(
        section 'XHTTP 节点管理'
        printf '  '; paint 90 'VLESS · xHTTP · TLS'; printf '\n\n'
        field '服务状态' "$state" "$tone"
        field '当前域名' "$domain" 35
        printf '\n'
        say '1. 安装 / 更新环境（保留现有配置）'
        say '2. 添加用户'
        say '3. 删除用户'
        say '4. 查看所有用户及链接'
        printf '\n'
        say '5. 彻底卸载'
        say '6. 重启 Xray 服务'
        say '7. 更新域名及证书'
        printf '\n'
        say '8. 退出'
    )
    printf '%s\n' "$menu"
}

new_uuid() { cat /proc/sys/kernel/random/uuid; }
download() {
    local -a progress=()
    if [[ ${show_install_output:-no} == yes && -t 2 && ${TERM:-dumb} != dumb ]]; then
        progress=(--progress-bar)
    fi
    curl "${progress[@]}" --fail --show-error --location --proto '=https' --tlsv1.2 \
        --retry 3 --connect-timeout 20 --max-time 300 "$1" -o "$2"
}
lock() { install -d -o root -g root -m 0700 /run/xy; exec 9>"$LOCK"; flock -w 120 9 || die '另一项操作仍在进行，请稍后再试。'; }

platform() {
    [[ $EUID -eq 0 ]] || die '请使用 root 或 sudo 运行。'
    [[ $(uname -s) == Linux && -d /run/systemd/system ]] || die '需要以 systemd 启动的 Linux 服务器。'
}

dependencies() {
    local c status pm service missing=no count=0
    local -a packages=(ca-certificates curl jq openssl socat cron util-linux iproute2 unzip tar)
    for c in curl jq openssl socat cron flock runuser ss unzip tar; do
        if [[ $c == cron ]] && ! command -v apt-get >/dev/null; then c=crond; fi
        command -v "$c" >/dev/null || missing=yes
    done
    if command -v apt-get >/dev/null; then
        service=cron
        [[ -s /etc/ssl/certs/ca-certificates.crt ]] || missing=yes
        if [[ $missing == no ]]; then
            if status=$(dpkg-query -W -f='${Status}\n' "${packages[@]}" 2>/dev/null); then
                while IFS= read -r c; do
                    [[ $c == *' ok installed' ]] || missing=yes
                    (( ++count ))
                done <<< "$status"
                (( count == ${#packages[@]} )) || missing=yes
            else
                missing=yes
            fi
        fi
        if [[ $missing == yes ]]; then
            run_logged apt-get update || return
            run_logged env DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}" || return
        fi
    elif command -v dnf >/dev/null || command -v yum >/dev/null; then
        service=crond
        if [[ $missing == yes || ! -s /etc/pki/tls/certs/ca-bundle.crt ]] ||
           ! rpm -q ca-certificates curl jq openssl socat cronie util-linux iproute unzip tar >/dev/null; then
            pm=$(command -v dnf || command -v yum)
            run_logged "$pm" install -y ca-certificates curl jq openssl socat cronie util-linux iproute unzip tar || return
        fi
    else
        say '不支持此包管理器。'; return 1
    fi
    if ! systemctl is-active --quiet "$service" || ! systemctl is-enabled --quiet "$service"; then
        systemctl enable --now "$service"
    fi
}

require_tools() {
    local c
    for c in jq flock runuser ss xray "$@"; do
        command -v "$c" >/dev/null || die "缺少 $c，请先选择菜单 1 安装/更新。"
    done
}

read_domain() {
    [[ -s $DOMAIN_FILE ]] || die "缺少域名记录，请先恢复 $DOMAIN_FILE。"
    local d
    d=$(<"$DOMAIN_FILE")
    domain_valid "$d" || die "保存的域名无效，请检查 $DOMAIN_FILE。"
    printf '%s' "$d"
}

identity() {
    local props name value
    props=$(systemctl show xray.service -p User -p Group -p DynamicUser) || die '无法读取 Xray 服务身份。'
    SERVICE_USER= SERVICE_GROUP=
    while IFS='=' read -r name value; do
        case $name in
            User) SERVICE_USER=$value;;
            Group) SERVICE_GROUP=$value;;
            DynamicUser) [[ $value != yes ]] || die '暂不支持自定义 DynamicUser 服务。';;
        esac
    done <<< "$props"
    SERVICE_USER=${SERVICE_USER:-root}
    if [[ -z $SERVICE_GROUP ]]; then
        SERVICE_GROUP=$(id -gn "$SERVICE_USER") || die 'Xray 服务用户不存在。'
    else
        id "$SERVICE_USER" >/dev/null || die 'Xray 服务用户不存在。'
    fi
}

directories() {
    identity
    # 目录由 root 持有，服务用户只有读取权限，不能替换证书。
    install -d -o root -g "$SERVICE_GROUP" -m 0750 "$CERT_DIR"
    install -d -o root -g root -m 0700 "$STAGE"
    install -d -m 0755 "$XRAY_DIR"
}

managed_config() {
    [[ -f $CONFIG ]] || die '没有配置，请先安装。'
    [[ -s $CONFIG ]] || die "配置文件为空，请从备份恢复 $CONFIG，已保留原文件。"
    jq -e --arg cert "$CERT" --arg key "$KEY" '
        (.inbounds | length) == 1 and
        .inbounds[0].protocol == "vless" and
        .inbounds[0].streamSettings.network == "xhttp" and
        .inbounds[0].streamSettings.security == "tls" and
        .inbounds[0].streamSettings.tlsSettings.certificates[0].certificateFile == $cert and
        .inbounds[0].streamSettings.tlsSettings.certificates[0].keyFile == $key and
        (.inbounds[0].settings.clients | type == "array" and length > 0)
    ' "$CONFIG" >/dev/null || die '配置不是此脚本支持的单入口 VLESS+xHTTP+TLS 格式，已停止，未覆盖配置。'
}

domain_valid() {
    local d=$1 label
    [[ ${#d} -le 253 && $d == *.* && $d != *[!a-zA-Z0-9.-]* ]] || return 1
    [[ $d != .* && $d != *. && $d != *..* ]] || return 1
    local -a labels
    IFS=. read -r -a labels <<< "$d"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && $label != -* && $label != *- ]] || return 1
    done
}

test_config() { run_logged xray run -test -config "$1"; }
configured_port() {
    jq -er '.inbounds[0].port | tonumber | select(. >= 1 and . <= 65535 and floor == .)' "$CONFIG"
}

listening() {
    local sockets
    sockets=$(ss -H -ltnp "sport = :$1") || return 1
    [[ $sockets == *"pid=$2,"* ]]
}

healthy_restart() {
    local port pid last= stable=0 i
    port=$(configured_port) || return 1
    # 首次启动时 systemd 可能尚未加载服务，只有失败状态才需要重置。
    if systemctl is-failed --quiet xray; then
        systemctl reset-failed xray || return 1
    fi
    systemctl restart xray || return 1
    # 同一进程连续四次持有配置端口才通过，防止把启动循环或其他进程当成成功。
    for (( i=0; i<20; i++ )); do
        pid=$(systemctl show -p MainPID --value xray) || return 1
        if [[ $pid =~ ^[1-9][0-9]*$ ]] && listening "$port" "$pid"; then
            if [[ $pid != "$last" ]]; then stable=0; last=$pid; fi
            if (( ++stable >= 4 )); then
                systemctl is-active --quiet xray
                return $?
            fi
        else
            stable=0
            if systemctl is-failed --quiet xray; then break; fi
        fi
        sleep 0.25
    done
    error "无法确认 Xray 持续监听 TCP $port，请检查服务日志。" >&2
    return 1
}

# 在目标文件所在文件系统创建临时文件，然后原子替换单个文件。
atomic_copy() {
    local tmp
    tmp=$(mktemp "${2}.xy.XXXXXX") || return 1
    if cp -aT -- "$1" "$tmp" && mv -fT -- "$tmp" "$2"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

# 调用方持有锁。多文件事务在普通错误、INT/TERM 时恢复；断电/SIGKILL 不在此保证内。
apply_config() (
    set -e
    local candidate=$1 with_cert=${2:-no} new_domain=${3:-} defer_service_restore=${4:-no} host_check backup armed=0 was_active=0 failed=0 f
    local keep_stopped=${5:-no}
    local -a changed=("$CONFIG")
    if [[ $with_cert == yes ]]; then changed+=("$CERT" "$KEY"); fi
    if [[ -n $new_domain ]]; then changed+=("$DOMAIN_FILE"); fi
    identity
    backup=$(mktemp -d "$XRAY_DIR/.xy-backup.XXXXXX")
    systemctl is-active --quiet xray && was_active=1
    finish() {
        local rc=$?
        trap - EXIT
        trap '' HUP INT TERM
        if (( armed )); then
            local target
            for target in "${changed[@]}"; do
                f=${target##*/}
                if [[ -f $backup/$f ]]; then
                    atomic_copy "$backup/$f" "$target" || failed=1
                elif [[ -f $backup/$f.absent ]]; then
                    rm -f -- "$target" || failed=1
                fi
            done
            if [[ $defer_service_restore != yes ]]; then
                if (( was_active )); then
                    healthy_restart || failed=1
                    if (( ! failed )); then record_deployment; fi
                else
                    systemctl stop xray || failed=1
                fi
            fi
            if (( failed )); then
                say "自动恢复未完全成功，备份保留于：$backup。请检查 journalctl -u xray -n 50。" >&2
                exit 1
            fi
            if [[ $defer_service_restore != yes ]]; then
                say '操作失败，已恢复操作前的配置/证书及服务状态。' >&2
            fi
        fi
        rm -rf -- "$backup"
        exit "$rc"
    }
    trap finish EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    jq -e . "$candidate" >/dev/null
    cp "$candidate" "$backup/new.json"
    if [[ $with_cert == yes ]]; then
        cp "$STAGE/server.crt" "$backup/staged.crt"
        cp "$STAGE/server.key" "$backup/staged.key"
        run_logged openssl x509 -in "$backup/staged.crt" -noout -checkend 86400
        host_check=$(openssl x509 -in "$backup/staged.crt" -noout -checkhost "${new_domain:-$(cat "$DOMAIN_FILE")}")
        [[ $host_check == *" does match certificate" ]] || die '证书与目标域名不匹配。'
        openssl x509 -in "$backup/staged.crt" -pubkey -noout > "$backup/cert.pub"
        openssl pkey -in "$backup/staged.key" -pubout > "$backup/key.pub"
        cmp -s "$backup/cert.pub" "$backup/key.pub" || die '证书和私钥不匹配。'
        jq --arg cert "$backup/staged.crt" --arg key "$backup/staged.key" '
            .inbounds[0].streamSettings.tlsSettings.certificates[0].certificateFile=$cert |
            .inbounds[0].streamSettings.tlsSettings.certificates[0].keyFile=$key
        ' "$candidate" > "$backup/test.json"
        test_config "$backup/test.json"
    else
        test_config "$backup/new.json"
    fi

    for f in "${changed[@]}"; do
        if [[ -e $f ]]; then cp -p -- "$f" "$backup/${f##*/}"
        else touch "$backup/${f##*/}.absent"; fi
    done
    armed=1
    if [[ $with_cert == yes ]]; then
        install -o root -g "$SERVICE_GROUP" -m 0640 "$backup/staged.crt" "$backup/new.crt"
        install -o root -g "$SERVICE_GROUP" -m 0640 "$backup/staged.key" "$backup/new.key"
        atomic_copy "$backup/new.crt" "$CERT"
        atomic_copy "$backup/new.key" "$KEY"
    fi
    chown root:"$SERVICE_GROUP" "$backup/new.json"
    chmod 0640 "$backup/new.json"
    atomic_copy "$backup/new.json" "$CONFIG"
    # 以实际服务身份检查文件可读性与配置，避免 root 检查通过而服务打不开私钥。
    run_logged runuser -u "$SERVICE_USER" -g "$SERVICE_GROUP" -- "$(command -v xray)" run -test -config "$CONFIG"
    if [[ -n $new_domain ]]; then
        printf '%s\n' "$new_domain" > "$backup/new.domain"
        chmod 0600 "$backup/new.domain"
        atomic_copy "$backup/new.domain" "$DOMAIN_FILE"
    fi
    if [[ $keep_stopped == yes ]] && (( ! was_active )); then
        rm -f -- "$STAMP"
        armed=0
        say '证书已部署，保留服务的停止状态。'
    else
        healthy_restart
        armed=0
        record_deployment
    fi
)

# 按域名查找续期配置。有效配置优先，避免创建专用目录后丢失旧证书来源。
select_acme() {
    local base suffix ext conf found=
    ACME_BASE=$ACME_HOME
    ECC=(--ecc)
    for ext in '' .removed; do
        for base in "$ACME_HOME" /root/.acme.sh; do
            for suffix in _ecc ''; do
                conf=$base/$DOMAIN$suffix/$DOMAIN.conf$ext
                [[ -f $conf ]] || continue
                [[ -z $found ]] || die '找到多份同域名证书配置，请先核对 ACME 目录和密钥类型。'
                [[ ! -L $conf && $(readlink -f -- "$conf") == "$conf" ]] ||
                    die '证书配置路径异常，已停止操作。'
                found=$conf
                ACME_BASE=$base
                if [[ -n $suffix ]]; then ECC=(--ecc); else ECC=(); fi
            done
        done
        if [[ -n $found ]]; then break; fi
    done
    ACME=$ACME_BASE/acme.sh
    [[ $ACME_BASE == "$ACME_HOME" || -x $ACME ]] || die '找不到原共享 ACME 工具，请检查 /root/.acme.sh。'
}

# 只读取部署字段，不执行 ACME 配置。无法确认归属的站点不能自动接管。
binding_fields='^Le_(Real(Cert|CACert|Key|FullChain)Path|ReloadCmd|InstallCertSuccessTime(Str)?)='
check_binding() {
    local file=$1 key value hook= managed_path=no
    [[ -f $file && ! -L $file && $(readlink -f -- "$file") == "$file" ]] || return 1
    while IFS='=' read -r key value || [[ -n $key ]]; do
        case $key in
            Le_RealCertPath|Le_RealCACertPath|Le_RealKeyPath|Le_RealFullChainPath|Le_ReloadCmd) ;;
            *) continue;;
        esac
        if [[ $value == \'*\' ]]; then value=${value:1:-1}; fi
        [[ -n $value ]] || continue
        if [[ $key == Le_ReloadCmd ]]; then
            if [[ $value == __ACME_BASE64__START_*__ACME_BASE64__END_ ]]; then
                value=${value#__ACME_BASE64__START_}
                value=$(printf '%s' "${value%__ACME_BASE64__END_}" | base64 -d) || return 1
            fi
            hook=$value
            case $hook in
                "$SCRIPT --renew-reload $DOMAIN"|"$SCRIPT --renew-reload") ;;
                'systemctl restart xray'|'systemctl restart xray.service'|'service xray restart') ;;
                *) return 1;;
            esac
        else
            case $value in
                "$CERT"|"$KEY"|"$CERT_DIR/staging/server.crt"|"$CERT_DIR/staging/server.key"|"$CERT_DIR/staging/$DOMAIN/server.crt"|"$CERT_DIR/staging/$DOMAIN/server.key") managed_path=yes;;
                *) return 1;;
            esac
        fi
    done < "$file"
    [[ -z $hook || $managed_path == yes || $hook == "$SCRIPT --renew-reload $DOMAIN" ]]
}

save_binding() {
    local conf=$1
    if [[ -f $conf ]]; then
        check_binding "$conf" || die "证书部署路径或回调归属不明，未接管 $DOMAIN。"
        awk -v re="$binding_fields" '$0 ~ re' "$conf" > "$work/binding.${#saved_bindings[@]}"
        saved_bindings+=("$conf")
    elif [[ -f $conf.removed ]]; then
        check_binding "$conf.removed" || die "已停用的 $DOMAIN 证书归属不明，未恢复。"
    fi
}

restore_binding() {
    local conf=$1 fields=$2 tmp
    [[ -f $conf && ! -L $conf && $(readlink -f -- "$conf") == "$conf" ]] || return 1
    if awk -v re="$binding_fields" '$0 ~ re' "$conf" | cmp -s - "$fields"; then return 0; fi
    tmp=$(mktemp "$conf.xy.XXXXXX") || return 1
    # 仅还原安装路径、回调和部署时间，保留刚续期的有效期和签发记录。
    if awk -v re="$binding_fields" '$0 !~ re' "$conf" > "$tmp" &&
       cat "$fields" >> "$tmp" && chown --reference="$conf" "$tmp" &&
       chmod --reference="$conf" "$tmp" && mv -fT -- "$tmp" "$conf"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

rollback_bindings() {
    local i failed=0
    for i in "${!saved_bindings[@]}"; do
        restore_binding "${saved_bindings[i]}" "$work/binding.$i" || failed=1
    done
    if [[ -n $pending_conf && -f $pending_conf && ! -L $pending_conf ]]; then
        if "$ACME" --home "$ACME_BASE" --remove -d "$DOMAIN" "${ECC[@]}" >/dev/null; then
            say "已撤回本次新增的 $DOMAIN 续期任务，保留证书存档。" >&2
        else
            warn "未能停止 $DOMAIN 的续期任务，请核对 ACME 日志。" >&2
            failed=1
        fi
    fi
    if (( failed )); then
        error "续期设置未能完全恢复，备份保留于 $work。" >&2
        return 1
    fi
}

prepare_certificate() {
    select_acme
    local rc acme_cert_dir=$ACME_BASE/$DOMAIN
    if (( ${#ECC[@]} )); then acme_cert_dir+=_ecc; fi
    save_binding "$acme_cert_dir/$DOMAIN.conf"
    if [[ ! -f $ACME ]]; then
        install -d -m 0700 "$ACME_HOME"
        download https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh "$work/acme.sh"
        sh -n "$work/acme.sh"
        cd "$work"
        run_logged sh ./acme.sh --install --home "$ACME_HOME" --no-cron --no-profile --accountemail "admin@$DOMAIN"
    fi
    if [[ $ACME_BASE == "$ACME_HOME" ]]; then
        # 单独的 cron 文件，避免 acme.sh 管理 root crontab 时影响其他安装。
        printf '%s\n' 'SHELL=/bin/sh' 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' \
            '17 3 * * * root /usr/local/bin/xy --renew-cron >>/var/log/xy-acme.log 2>&1' > "$work/xy-acme"
        if ! cmp -s "$work/xy-acme" /etc/cron.d/xy-acme ||
           [[ $(stat -c '%u:%g:%a' /etc/cron.d/xy-acme) != 0:0:644 ]]; then
            install -o root -g root -m 0644 "$work/xy-acme" /etc/cron.d/xy-acme
        fi
    fi
    # 同一环境一天只在交互操作中成功检查一次，定时任务仍照常自动升级。
    local marker=/run/xy/acme-local.checked last=0
    [[ $ACME_BASE == "$ACME_HOME" ]] || marker=/run/xy/acme-shared.checked
    if [[ -s $marker ]]; then last=$(<"$marker"); fi
    if [[ ! $last =~ ^[0-9]{1,12}$ ]] || (( EPOCHSECONDS < last || EPOCHSECONDS - last >= 86400 )); then
        if run_logged "$ACME" --home "$ACME_BASE" --upgrade --auto-upgrade; then
            printf '%s\n' "$EPOCHSECONDS" > "$marker" || :
        else
            warn 'ACME 工具更新失败，继续使用已安装的工具处理证书。'
        fi
    fi
    if [[ ! -e $acme_cert_dir/$DOMAIN.conf && ( ${1:-} == first || ${1:-} == switch ) ]]; then
        pending_conf=$acme_cert_dir/$DOMAIN.conf
    fi
    # acme.sh --remove 将续期配置改名；切回曾使用的域名时恢复完整配置。
    if [[ ! -f $acme_cert_dir/$DOMAIN.conf && -f $acme_cert_dir/$DOMAIN.conf.removed ]]; then
        cp -p -- "$acme_cert_dir/$DOMAIN.conf.removed" "$acme_cert_dir/$DOMAIN.conf"
    fi
    if [[ ! -s $acme_cert_dir/fullchain.cer ]]; then
        [[ -z $(ss -H -ltn 'sport = :80') ]] || die 'TCP 80 已被占用，无法使用 standalone 验证。'
        say '申请证书：公网 TCP 80 必须可达；如有 AAAA 记录，IPv6 也须正确。'
        rc=0
        XY_STAGE_ONLY=1 run_logged "$ACME" --home "$ACME_BASE" --issue --server letsencrypt --standalone --keylength ec-384 -d "$DOMAIN" || rc=$?
        [[ $rc -eq 0 || $rc -eq 2 ]] || die "证书申请失败（退出码 $rc）。"
    fi
    # 每个域名单独暂存；回调检查当前域名，防止旧域名覆盖新证书。
    STAGE=$CERT_DIR/staging/$DOMAIN
    install -d -o root -g root -m 0700 "$STAGE"
    # 永久保存正式回调；仅本次子进程继承跳过标志，由下方事务完成部署。
    # 标志不会写入 acme 配置/cron，即使本次部署失败，后续回调仍然有效。
    XY_STAGE_ONLY=1 run_logged "$ACME" --home "$ACME_BASE" --install-cert -d "$DOMAIN" "${ECC[@]}" \
        --key-file "$STAGE/server.key" --fullchain-file "$STAGE/server.crt" --reloadcmd "$SCRIPT --renew-reload $DOMAIN"
    if [[ ${FORCE_RENEW:-no} == yes ]] || ! openssl x509 -in "$STAGE/server.crt" -noout -checkend 86400 >/dev/null; then
        [[ -z $(ss -H -ltn 'sport = :80') ]] || die 'TCP 80 已被占用，证书无法续期。'
        local -a force_args=()
        [[ ${FORCE_RENEW:-no} != yes ]] || force_args=(--force)
        rc=0
        XY_STAGE_ONLY=1 run_logged "$ACME" --home "$ACME_BASE" --renew -d "$DOMAIN" "${ECC[@]}" "${force_args[@]}" || rc=$?
        [[ $rc -eq 0 || $rc -eq 2 ]] || die "证书续期失败（退出码 $rc）。"
    fi
}

# 首次安装先收集并确认参数；输入错误在当前项目重试。
installation_inputs() {
    local confirm
    INSTALL_CONFIRMED=no
    while true; do
        section '配置节点'
        hint '域名需要提前解析到这台服务器，不含协议、端口或路径。'
        while true; do
            ask DOMAIN '请输入域名（已解析到本服务器）：'
            DOMAIN=${DOMAIN,,}
            if domain_valid "$DOMAIN"; then break; fi
            warn '域名格式错误，请使用普通域名或 Punycode，不含协议/端口/路径。'
        done
        hint '回车使用默认端口 443；80 端口留给证书申请及续期。'
        while true; do
            ask PORT '监听端口 [443]：'; PORT=${PORT:-443}
            if [[ ! $PORT =~ ^[0-9]{1,5}$ ]]; then
                warn '端口必须是 1–65535 的整数。'; continue
            fi
            PORT=$((10#$PORT))
            if (( PORT < 1 || PORT > 65535 || PORT == 80 )); then
                warn '端口须为 1–65535，且保留 80 给证书验证。'; continue
            fi
            if [[ -n $(ss -H -ltn "sport = :$PORT") ]]; then
                warn "TCP $PORT 已被占用，请选择其他端口。"; continue
            fi
            break
        done
        hint '回车使用默认路径 /；客户端需要填写相同路径。'
        while true; do
            ask XPATH 'xHTTP 路径 [/]：'; XPATH=${XPATH:-/}
            if [[ $XPATH == /* && $XPATH != *[[:space:]]* && $XPATH != *\?* && $XPATH != *\#* ]]; then break; fi
            warn '路径须以 / 开头，且不包含空白、? 或 #。'
        done
        section '请确认节点信息'
        field '服务器地址' "$DOMAIN" 35
        field '监听端口' "$PORT" 94
        field 'xHTTP 路径' "$XPATH" 94
        field 'TLS' '已启用' 32
        hint '公网 TCP 80 和节点端口须放行。确认后开始安装 Xray 并准备证书。'
        while true; do
            ask confirm '确认并继续？[Y/n]（输入 e 重新填写）：'
            case $confirm in
                ''|y|Y) INSTALL_CONFIRMED=yes; return 0;;
                n|N) say '已取消安装，未安装 Xray 或申请证书。'; return 0;;
                e|E) break;;
                *) warn '请输入 Y、N 或 E；回车确认。';;
            esac
        done
    done
}

installation_failure() {
    local phase=$1 rc=$2
    error "安装未完成：$phase（退出码 $rc）。"
    case $phase in
        '检查系统及依赖') hint '请检查软件源、服务器网络及 apt/dpkg 是否被其他进程占用。';;
        '检查已有配置') hint '请核对配置文件和域名记录，原文件已保留。';;
        '配置节点') hint '请输入有效的域名、未被占用的端口和 xHTTP 路径。';;
        '查询 Xray 版本') hint '请稍后选择 1 重试，尚未替换 Xray 核心。';;
        '安装 / 更新 Xray') hint '请检查上方安装器输出及 GitHub 下载连接。';;
        '准备域名证书') hint '请先查看上方 ACME 错误。若域名验证失败，请核对 A/AAAA 解析、TCP 80 放行及占用情况。';;
        *) hint '请运行 journalctl -u xray -n 50 --no-pager 查看服务日志；如显示备份路径，请保留备份。';;
    esac
}

# 调用方持有锁。先恢复磁盘上的旧核心和配置，再恢复服务。
restore_xray_upgrade() {
    local backup=$1 previous_invocation=$2 was_active=$3 previous_enabled=$4
    shift 4
    local file entry current_enabled invocation metadata current failed=0
    for file in "$@"; do
        entry=$backup$file
        if [[ -e $entry || -L $entry ]]; then
            # 上游可能尚未写入就已失败。保留未变文件的 inode 和运行中核心。
            if [[ -f $entry && ! -L $entry && -f $file && ! -L $file ]] &&
               metadata=$(stat -c '%f:%u:%g:%y' -- "$entry") &&
               current=$(stat -c '%f:%u:%g:%y' -- "$file") &&
               [[ $metadata == "$current" ]] && cmp -s -- "$entry" "$file"; then
                continue
            fi
            atomic_copy "$entry" "$file" || failed=1
        else
            rm -f -- "$file" || failed=1
        fi
    done
    current_enabled=$(systemctl is-enabled xray) || :
    if [[ $current_enabled != "$previous_enabled" ]]; then
        case $previous_enabled in
            enabled) systemctl enable xray || failed=1;;
            disabled) systemctl disable xray || failed=1;;
            enabled-runtime)
                systemctl disable xray && systemctl enable --runtime xray || failed=1
                ;;
            *) failed=1;;
        esac
    fi
    # 验证或下载失败时，旧进程可能仍在正常运行。
    if (( was_active )); then
        invocation=$(systemctl show -p InvocationID --value xray) || invocation=
        if [[ -z $invocation || $invocation != "$previous_invocation" ]] ||
           ! systemctl is-active --quiet xray; then
            healthy_restart || failed=1
            if (( ! failed )); then record_deployment; fi
        fi
    elif systemctl is-active --quiet xray; then
        systemctl stop xray || failed=1
    fi
    return "$failed"
}

deployment_fingerprint() {
    local state pid file port
    state=$(systemctl show -p InvocationID -p MainPID -p ActiveState -p NeedDaemonReload xray) || return 1
    [[ $state == *'NeedDaemonReload=no'* && $state == *'ActiveState=active'* ]] || return 1
    pid=${state#*MainPID=}
    pid=${pid%%$'\n'*}
    [[ $pid =~ ^[1-9][0-9]*$ && /proc/$pid/exe -ef /usr/local/bin/xray ]] || return 1
    port=$(configured_port) && listening "$port" "$pid" || return 1
    {
        printf '%s\n' "$state"
        systemctl cat xray || return 1
        for file in "${DEPLOY_FILES[@]}"; do
            if [[ -f $file ]]; then
                stat -Lc '%a %u %g' -- "$file" && sha256sum -- "$file" || return 1
            else
                printf 'missing %s\n' "$file"
            fi
        done
    } | sha256sum
}

# 缓存仅用于跳过重复部署。记录失败不影响服务，下次执行完整部署。
record_deployment() {
    local fingerprint tmp=
    if fingerprint=$(deployment_fingerprint) &&
       tmp=$(mktemp "$STAMP.XXXXXX") &&
       printf '%s\n' "$fingerprint" > "$tmp" && mv -fT -- "$tmp" "$STAMP"; then
        return 0
    fi
    [[ -z $tmp ]] || rm -f -- "$tmp" || :
    rm -f -- "$STAMP" || :
    warn '未能记录部署状态，下次更新会重新检查并部署。' >&2
}

deployment_matches() {
    local fingerprint
    [[ -s $STAMP && -s $CONFIG && -s $DOMAIN_FILE ]] &&
        cmp -s "$1" "$CONFIG" &&
        cmp -s "$STAGE/server.crt" "$CERT" && cmp -s "$STAGE/server.key" "$KEY" &&
        openssl x509 -in "$CERT" -noout -checkend 86400 >/dev/null &&
        fingerprint=$(deployment_fingerprint) && [[ $fingerprint == "$(<"$STAMP")" ]]
}

# 只查稳定版，固定本轮安装的目标。查询失败不能视为已经是最新版本。
latest_release() {
    local status tag
    status=$(curl -sS --location --proto '=https' --tlsv1.2 --retry 2 \
        --connect-timeout 10 --max-time 35 -o "$work/release.json" \
        -w '%{http_code}' "$RELEASE_URL") || die '无法连接 GitHub 版本接口。'
    if [[ $status != 200 ]]; then
        if [[ $status == 403 || $status == 429 ]] &&
           jq -e '(.message // "") | test("rate limit";"i")' "$work/release.json" >/dev/null 2>&1; then
            die "GitHub API 请求受限（HTTP $status）。"
        fi
        die "GitHub 版本接口返回 HTTP $status。"
    fi
    tag=$(jq -er 'select(.draft == false and .prerelease == false) | .tag_name' "$work/release.json") ||
        die 'GitHub 未返回有效稳定版。'
    [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'Xray 稳定版本号格式异常。'
    printf '%s' "$tag"
}

current_release() {
    local output label version rest
    output=$(/usr/local/bin/xray -version) || return 1
    read -r label version rest <<< "$output"
    [[ $label == Xray && $version =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf 'v%s' "${version#v}"
}

install_xray() (
    set -e
    local work= existing=0 rollback=0 was_active=0 invocation= enabled= file
    local first_installer=0 new_service=0 load_state= managed=0 skip_core=0
    local current= latest= selected= links= core_result= cert_result= service_result=
    local -a version_args=()
    local PORT XPATH UUID INSTALL_CONFIRMED phase='检查系统及依赖' show_install_output=yes
    local core=/usr/local/bin/xray geodata=/usr/local/share/xray
    local -a upgrade_files=("${DEPLOY_FILES[@]}") saved_bindings=()
    local pending_conf= binding_commit=0 preserve_work=0
    finish_install() {
        local rc=$?
        trap '' HUP INT TERM
        if (( rc != 0 && first_installer && new_service )) && [[ -f /etc/systemd/system/xray.service ]]; then
            systemctl disable --now xray || warn '新建服务未能完全停止，请检查 systemctl status xray。' >&2
        fi
        if (( rc != 0 && first_installer )) && [[ -f $CONFIG && ! -L $CONFIG ]] &&
           { [[ ! -s $CONFIG ]] || jq -es 'length == 1 and .[0] == {}' "$CONFIG" >/dev/null 2>&1; }; then
            rm -f -- "$CONFIG" || warn '未能清理首次安装的占位配置。'
        fi
        if (( rc != 0 && ! binding_commit )); then
            rollback_bindings || preserve_work=1
        fi
        if (( rollback )); then
            if ! restore_xray_upgrade "$work/previous" "$invocation" "$was_active" "$enabled" "${upgrade_files[@]}"; then
                error "升级恢复未完成，备份保留于：$work/previous。" >&2
                return 1
            fi
            say '升级失败，已恢复原 Xray 核心、配置、证书及服务状态。' >&2
        fi
        if (( rc != 0 )); then installation_failure "$phase" "$rc" >&2; fi
        [[ -z $work || $preserve_work == 1 ]] || rm -rf -- "$work"
        return "$rc"
    }
    trap 'finish_install || exit $?' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    section '安装 / 更新环境'
    hint '按阶段完成依赖、Xray、证书和服务部署，请等待每一步结束。'
    stage 1 4 '检查系统及依赖…'
    dependencies
    success '系统依赖检查完成。'
    if [[ -f $CONFIG ]]; then
        phase='检查已有配置'
        existing=1
    else
        phase='配置节点'
        installation_inputs
        [[ $INSTALL_CONFIRMED == yes ]] || exit 0
    fi
    lock
    if (( existing )); then
        managed_config
        DOMAIN=$(read_domain)
        links=$(collect_links "$CONFIG" "$DOMAIN")
    else
        [[ ! -e $CONFIG ]] || die '其他操作已创建配置，请重新打开菜单 1。'
        local listeners
        listeners=$(ss -H -ltn "sport = :$PORT")
        [[ -z $listeners ]] || die "TCP $PORT 已被占用，请重新选择端口。"
    fi
    work=$(mktemp -d)
    phase='查询 Xray 版本'
    stage 2 4 '检查 Xray 版本…'
    if (( existing )); then
        cp -p -- "$CONFIG" "$work/candidate.json"
        if [[ -f $core && -f /etc/systemd/system/xray.service ]]; then managed=1; fi
    fi
    if [[ ! -e $core ]] || current=$(current_release); then
        latest=$(latest_release)
        selected=$latest
        if [[ -n $current ]]; then
            # 保留比稳定版更新的核心。不要让 --version 造成降级。
            selected=$(printf '%s\n' "$current" "$latest" | LC_ALL=C sort -V | tail -n 1)
            if [[ $selected == "$current" ]] && (( managed )); then
                skip_core=1
                core_result="$current（版本未变）"
            fi
        fi
        version_args=(--version "$selected")
    else
        warn '当前版本格式不明，交由官方安装器检查，保留完整升级保护。'
    fi
    phase='安装 / 更新 Xray'
    if (( ! skip_core )); then
        download "$INSTALL_URL" "$work/install-release.sh"
        bash -n "$work/install-release.sh"
    fi
    if (( skip_core )); then
        say "保留 Xray $current，跳过核心下载和备份。"
    elif (( managed )); then
        invocation=$(systemctl show -p InvocationID --value xray)
        if systemctl is-active --quiet xray; then was_active=1; fi
        enabled=$(systemctl is-enabled xray) || :
        for file in "${upgrade_files[@]}"; do
            if [[ -e $file || -L $file ]]; then
                mkdir -p -- "$work/previous${file%/*}"
                cp -a -- "$file" "$work/previous$file"
            fi
        done
        rollback=1
        # 临时目录隔离上游的递归权限修改，保留现有服务单元及日志。
        run_logged env -u JSONS_PATH DAT_PATH="$work/geodata" JSON_PATH="$work/config" \
            bash "$work/install-release.sh" install "${version_args[@]}" --manually-restart-later --no-update-service --without-logfiles
        if [[ -d $work/geodata ]]; then
            [[ -s $work/geodata/geoip.dat && -s $work/geodata/geosite.dat ]] ||
                die 'Xray 数据文件不完整。'
            if [[ ! -d $geodata ]]; then
                install -d -o xray -g xray -m 0755 "$geodata"
            fi
            atomic_copy "$work/geodata/geoip.dat" "$geodata/geoip.dat"
            atomic_copy "$work/geodata/geosite.dat" "$geodata/geosite.dat"
        fi
    else
        if (( ! existing )); then
            first_installer=1
            load_state=$(systemctl show -p LoadState --value xray.service) || :
            if [[ $load_state == not-found && ! -e /etc/systemd/system/xray.service &&
                  ! -L /etc/systemd/system/xray.service ]]; then
                new_service=1
            fi
        fi
        run_logged bash "$work/install-release.sh" install "${version_args[@]}"
    fi
    if (( ! skip_core )); then
        if [[ -n $selected ]]; then
            [[ $(current_release) == "$selected" ]] || die '安装后的版本与目标不一致。'
        fi
        core_result=$(current_release) || core_result='已完成检查'
        success "Xray 核心 $core_result"
    fi
    if (( ! existing )); then
        # 官方安装器可能写入空配置；失败重试时不能把它误认成已有节点。
        if [[ -e $CONFIG || -L $CONFIG ]]; then
            [[ -f $CONFIG && ! -L $CONFIG ]] &&
                { [[ ! -s $CONFIG ]] || jq -es 'length == 1 and .[0] == {}' "$CONFIG" >/dev/null; } ||
                die '发现非空配置，已保留文件并停止安装。'
            rm -f -- "$CONFIG"
        fi
    fi
    require_tools openssl curl
    directories
    if (( existing )); then
        say '已有配置：保留全部用户、UUID、端口和路径。'
    else
        UUID=$(new_uuid)
        jq -n --argjson port "$PORT" --arg id "$UUID" --arg path "$XPATH" --arg cert "$CERT" --arg key "$KEY" '
          {log:{loglevel:"warning"},inbounds:[{port:$port,protocol:"vless",
          settings:{clients:[{id:$id,email:"admin"}],decryption:"none"},
          streamSettings:{network:"xhttp",security:"tls",xhttpSettings:{path:$path},
          tlsSettings:{certificates:[{certificateFile:$cert,keyFile:$key}]}}}],
          outbounds:[{protocol:"freedom"}]}
        ' > "$work/candidate.json"
        links=$(collect_links "$work/candidate.json" "$DOMAIN")
    fi
    phase='准备域名证书'
    stage 3 4 '准备域名证书…'
    if (( existing )); then prepare_certificate; else prepare_certificate first; fi
    if cmp -s "$STAGE/server.crt" "$CERT" && cmp -s "$STAGE/server.key" "$KEY"; then
        cert_result='复用已有证书'
    else
        cert_result='已部署新证书'
    fi
    phase='检查配置并启动服务'
    stage 4 4 '检查配置及服务…'
    service_result='运行中（已重新部署）'
    if (( ! existing )); then service_result='运行中'; fi
    if (( managed && skip_core )) && deployment_matches "$work/candidate.json"; then
        service_result='运行中（未重启）'
        say '部署文件与运行状态一致，跳过重启。'
    elif (( rollback || new_service )); then
        apply_config "$work/candidate.json" yes "$DOMAIN" yes
    else
        apply_config "$work/candidate.json" yes "$DOMAIN"
    fi
    first_installer=0
    if [[ $(systemctl is-enabled xray 2>/dev/null) != enabled ]]; then systemctl enable xray; fi
    rollback=0
    binding_commit=1
    exec 9>&-
    section '安装结果'
    say "安装阶段 $(installation_bar 4 4)"
    printf '\n'
    field 'Xray 核心' "$core_result" 94
    field '域名证书' "$cert_result" 32
    field '服务状态' "$service_result" 32
    success '安装/更新完成；证书续期回调已注册。'
    show_links "$links"
    hint '以后输入 xy 打开管理菜单；普通用户使用 sudo xy。'
)

# 不要求系统安装 logrotate。仅保留一份旧日志，在已持有管理锁时执行。
rotate_renew_log() {
    local file=$1 size
    [[ -f $file && ! -L $file ]] || return 0
    size=$(stat -c %s -- "$file") || return 0
    if (( size >= 1048576 )); then
        mv -fT -- "$file" "$file.1" || warn "日志轮转失败：$file" >&2
    fi
}

renew_cron() (
    set -e
    local rc=0
    lock
    XY_CRON_LOCK=1 "$ACME_HOME/acme.sh" --cron --home "$ACME_HOME" || rc=$?
    rotate_renew_log /var/log/xy-acme.log
    exit "$rc"
)

renew_reload() (
    set -e
    [[ ${XY_STAGE_ONLY:-0} != 1 ]] || exit 0
    if [[ ${XY_CRON_LOCK:-0} == 1 ]]; then
        [[ /proc/self/fd/9 -ef $LOCK ]] && flock -n 9 || die '证书续期未取得有效操作锁。'
    else
        lock
    fi
    rotate_renew_log /var/log/xray_cron_error.log
    exec >>/var/log/xray_cron_error.log 2>&1
    require_tools openssl
    managed_config
    if [[ -n ${1:-} ]]; then
        domain_valid "$1" || die '续期回调域名无效。'
        [[ $1 == "$(cat "$DOMAIN_FILE")" ]] || { say '忽略旧域名的续期回调。'; exit 0; }
        STAGE=$CERT_DIR/staging/$1
    fi
    local keep_stopped=no state
    state=$(systemctl show -p ActiveState --value xray)
    if [[ $state == inactive ]]; then keep_stopped=yes; fi
    directories
    if deployment_matches "$CONFIG"; then
        say '证书及运行状态未变，跳过重启。'
        exit 0
    fi
    apply_config "$CONFIG" yes '' no "$keep_stopped"
)

restart_xray() (
    set -e
    require_tools
    lock
    managed_config
    identity
    section '重启 Xray 服务'
    stage 1 2 '检查现有配置…'
    run_logged runuser -u "$SERVICE_USER" -g "$SERVICE_GROUP" -- "$(command -v xray)" run -test -config "$CONFIG"
    stage 2 2 '正在重启 Xray，连接会短暂中断…'
    if healthy_restart; then
        record_deployment
        success 'Xray 服务已重启并正常运行。'
    else
        error 'Xray 重启失败，请查看 journalctl -u xray -n 50 --no-pager。' >&2
        exit 1
    fi
)

# 调用方持有管理锁；只清理已停止续期的旧域名单个证书目录。
cleanup_old_domain_cert() {
    local old_domain=$1 old_base=$2 suffix=$3 archive staging target legacy=no
    domain_valid "$old_domain" || return 1
    [[ $old_domain != "$(cat "$DOMAIN_FILE")" ]] || return 1
    systemctl is-active --quiet xray || return 1
    [[ $old_base == "$ACME_HOME" || $old_base == /root/.acme.sh ]] || return 1
    [[ $suffix == "" || $suffix == _ecc ]] || return 1
    archive=$old_base/$old_domain$suffix
    staging=$CERT_DIR/staging/$old_domain
    # 保留仍在续期或归属不明的存档，不能因清理绕过停止续期失败。
    [[ ! -e $archive/$old_domain.conf && -f $archive/$old_domain.conf.removed ]] || return 1
    # 拒绝符号链接及目录重定向，删除目标必须精确位于预期路径。
    for target in "$archive" "$staging"; do
        [[ ! -L $target ]] || return 1
        if [[ -e $target ]]; then
            [[ $(readlink -f -- "$target") == "$target" ]] || return 1
        fi
    done
    # 兼容早期版本的公共暂存文件：仅在证书与旧存档完全相同时清理。
    if cmp -s "$archive/fullchain.cer" "$CERT_DIR/staging/server.crt"; then
        for target in "$CERT_DIR/staging/server.crt" "$CERT_DIR/staging/server.key"; do
            [[ ! -L $target ]] || return 1
            if [[ -e $target ]]; then
                [[ $(readlink -f -- "$target") == "$target" ]] || return 1
            fi
        done
        legacy=yes
    fi
    rm -rf -- "$archive" "$staging" || return 1
    if [[ $legacy == yes ]]; then
        rm -f -- "$CERT_DIR/staging/server.crt" "$CERT_DIR/staging/server.key" || return 1
    fi
    say "已清理旧域名 $old_domain 的证书存档和暂存文件。"
}

update_domain_cert() (
    set -e
    require_tools openssl curl
    local OLD_DOMAIN DOMAIN CONFIRM FORCE_RENEW=no work old_acme old_base links
    local -a old_ecc saved_bindings=()
    local pending_conf= binding_commit=0 old_suffix=
    managed_config
    OLD_DOMAIN=$(read_domain)
    section '更新域名及证书'
    field '当前域名' "$OLD_DOMAIN" 35
    ask DOMAIN '请输入新域名（留空保留当前域名，仅更新证书）：'
    DOMAIN=${DOMAIN:-$OLD_DOMAIN}
    DOMAIN=${DOMAIN,,}
    domain_valid "$DOMAIN" || die '域名格式错误，请使用普通域名或 Punycode，不含协议/端口/路径。'
    if [[ $DOMAIN == "$OLD_DOMAIN" ]]; then
        ask CONFIRM '强制重新签发证书？重复操作可能触发 CA 限额 [y/N]：'
        [[ ! $CONFIRM =~ ^[Yy]$ ]] || FORCE_RENEW=yes
    fi
    field '目标域名' "$DOMAIN" 35
    warn '请确认域名已解析到本服务器，公网 TCP 80 可达。重新部署时连接会短暂中断。'
    ask CONFIRM '确定更新域名及证书？[y/N]：'
    [[ $CONFIRM =~ ^[Yy]$ ]] || exit 0
    lock
    managed_config
    [[ $(cat "$DOMAIN_FILE") == "$OLD_DOMAIN" ]] || die '域名已被其他操作修改，请重新打开此功能。'
    directories
    work=$(mktemp -d)
    finish_domain() {
        local rc=$?
        trap - EXIT
        trap '' HUP INT TERM
        if (( rc != 0 && ! binding_commit )); then
            rollback_bindings || exit 1
        fi
        rm -rf -- "$work"
        exit "$rc"
    }
    trap finish_domain EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    cp "$CONFIG" "$work/candidate.json"
    links=$(collect_links "$work/candidate.json" "$DOMAIN")

    stage 1 3 '准备原域名续期配置…'
    # 先迁移旧域名的回调；后续申请/部署失败时旧域名仍可续期。
    local target_domain=$DOMAIN
    DOMAIN=$OLD_DOMAIN
    select_acme
    old_acme=$ACME; old_base=$ACME_BASE; old_ecc=("${ECC[@]}")
    [[ -f $old_acme ]] || die '找不到原 ACME 环境，请先选择菜单 1 安装/更新。'
    if [[ $target_domain != "$OLD_DOMAIN" ]]; then
        if (( ${#old_ecc[@]} )); then old_suffix=_ecc; fi
        save_binding "$old_base/$OLD_DOMAIN$old_suffix/$OLD_DOMAIN.conf"
        install -d -o root -g root -m 0700 "$CERT_DIR/staging/$OLD_DOMAIN"
        XY_STAGE_ONLY=1 run_logged "$old_acme" --home "$old_base" --install-cert -d "$OLD_DOMAIN" "${old_ecc[@]}" \
            --key-file "$CERT_DIR/staging/$OLD_DOMAIN/server.key" \
            --fullchain-file "$CERT_DIR/staging/$OLD_DOMAIN/server.crt" \
            --reloadcmd "$SCRIPT --renew-reload $OLD_DOMAIN"
    fi
    DOMAIN=$target_domain
    stage 2 3 '准备目标域名证书…'
    if [[ $DOMAIN == "$OLD_DOMAIN" ]]; then prepare_certificate; else prepare_certificate switch; fi
    stage 3 3 '检查并部署域名及证书…'
    if [[ $DOMAIN == "$OLD_DOMAIN" && $FORCE_RENEW == no ]] && deployment_matches "$work/candidate.json"; then
        binding_commit=1
        success '证书有效，配置和运行状态未变，已跳过重启。'
        exec 9>&-
        show_links "$links"
        exit 0
    fi
    apply_config "$work/candidate.json" yes "$DOMAIN"
    binding_commit=1
    if [[ $DOMAIN != "$OLD_DOMAIN" ]]; then
        # 成功切换后才停止旧域名续期，旧证书存档保留。
        if ! "$old_acme" --home "$old_base" --remove -d "$OLD_DOMAIN" "${old_ecc[@]}"; then
            say '提示：旧域名续期未能停止，其回调会被忽略；请检查 ACME 日志。' >&2
        fi
    fi
    exec 9>&-
    success '域名及证书更新完成。用户、UUID、端口和路径已保留。'
    if [[ $DOMAIN != "$OLD_DOMAIN" ]]; then say '请使用下方新链接更新客户端。'; fi
    show_links "$links"
    if [[ $DOMAIN != "$OLD_DOMAIN" ]]; then
        field '待清理旧域名' "$OLD_DOMAIN" 35
        warn '请先使用新链接确认客户端可以连接；清理后切回旧域名需要重新申请证书。'
        CONFIRM=
        prompt '是否清理旧域名证书？[y/N]：'
        if ! read -r CONFIRM; then
            say '未确认清理，已保留旧域名证书。'
        elif [[ $CONFIRM =~ ^[Yy]$ ]]; then
            lock
            if [[ $(cat "$DOMAIN_FILE") != "$DOMAIN" ]] ||
               ! cleanup_old_domain_cert "$OLD_DOMAIN" "$old_base" "$old_suffix"; then
                say '旧证书未能安全清理，已保留未删除的文件；新域名更新已完成。' >&2
            fi
        else
            say '已保留旧域名证书。'
        fi
    fi
)

add_user() (
    set -e
    require_tools
    local EMAIL UUID temp domain links
    section '添加用户'
    ask EMAIL '请输入新用户名/邮箱：'
    [[ -n $EMAIL && ${#EMAIL} -le 128 && $EMAIL != *[[:cntrl:]]* ]] || die '用户名须为 1–128 字符且不含控制字符。'
    lock
    managed_config
    domain=$(read_domain)
    jq -e --arg email "$EMAIL" 'any(.inbounds[0].settings.clients[]; .email==$email)' "$CONFIG" >/dev/null && die '此用户名已存在。'
    temp=$(mktemp "$XRAY_DIR/.xy-candidate.XXXXXX")
    trap 'rm -f -- "$temp"' EXIT
    UUID=$(new_uuid)
    jq --arg id "$UUID" --arg email "$EMAIL" '.inbounds[0].settings.clients += [{id:$id,email:$email}]' "$CONFIG" > "$temp"
    links=$(collect_links "$temp" "$domain" "$EMAIL" "$UUID")
    apply_config "$temp"
    exec 9>&-
    success "已添加用户：$EMAIL"
    show_links "$links"
)

del_user() (
    set -e
    require_tools
    local EMAIL CONFIRM temp clients selected
    managed_config
    section '删除用户'
    say '现有用户：'
    clients=$(jq -ce '.inbounds[0].settings.clients' "$CONFIG")
    jq -r '.[].email' <<< "$clients"
    ask EMAIL '请输入要删除的用户名/邮箱：'
    [[ -n $EMAIL ]] || exit 0
    selected=$(jq -er --arg name "$EMAIL" '[.[] | select(.email==$name)] |
        select(length == 1) | .[0].id | select(type=="string" and length>0)' <<< "$clients") ||
        die '用户不存在或用户名重复。'
    field '待删除用户' "$EMAIL" 94
    warn '删除后，该用户的客户端将无法连接。'
    ask CONFIRM "确定删除 $EMAIL？[y/N]："
    [[ $CONFIRM =~ ^[Yy]$ ]] || exit 0
    lock
    managed_config
    jq -e --arg name "$EMAIL" --arg id "$selected" '
        [.inbounds[0].settings.clients[] | select(.email==$name)] |
        length == 1 and .[0].id == $id' "$CONFIG" >/dev/null ||
        die '用户已被其他操作删除或替换，请重新确认。'
    temp=$(mktemp "$XRAY_DIR/.xy-candidate.XXXXXX")
    trap 'rm -f -- "$temp"' EXIT
    jq --arg email "$EMAIL" '.inbounds[0].settings.clients |= map(select(.email!=$email))' "$CONFIG" > "$temp"
    jq -e '.inbounds[0].settings.clients | length > 0' "$temp" >/dev/null || die '至少需要保留一个用户。'
    apply_config "$temp"
    success "已删除用户：$EMAIL"
)

# 在持锁期间校验并生成快照，先确认能导出再提交。终端显示不占用锁。
collect_links() {
    local config=$1 domain=$2
    domain_valid "$domain" || die '域名记录异常，无法生成链接。'
    jq -er --arg domain "$domain" --arg email "${3:-}" --arg uuid "${4:-}" '
        .inbounds[0] as $inbound |
        ($inbound.port | tonumber) as $port |
        if ($port >= 1 and $port <= 65535 and ($port|floor)==$port)
        then . else error("无效的监听端口") end |
        ($inbound.streamSettings.xhttpSettings.path // "/") as $raw |
        if ($raw | type=="string" and startswith("/") and (test("[[:cntrl:][:space:]?#]")|not))
        then . else error("无效的 xHTTP 路径") end |
        ($raw | @uri) as $path |
        (if $uuid == "" then $inbound.settings.clients else
          [$inbound.settings.clients[] | select(.id==$uuid and .email==$email)] end)[] |
        if ((.id | type) != "string" or (.id | length) == 0 or (.email | type) != "string"
            or (.email | test("[[:cntrl:]]")) or (.id | test("[[:cntrl:][:space:]@?#]")))
        then error("配置中的用户信息不完整") else . end |
        "\(.email)\u001f" +
        "vless://\(.id)@\($domain):\($port)?encryption=none&security=tls&type=xhttp&path=\($path)#\(.email | @uri)"
    ' "$config" || die '无法生成节点链接，请核对端口、路径和用户信息。'
}

render_links() {
    local email link format
    format=$'\n  用户名      %s\n%s\n'
    if color_enabled; then
        format=$'\n  用户名      \033[94m%s\033[0m\n\033[32m%s\033[0m\n'
    fi
    while IFS=$'\x1f' read -r email link; do
        printf "$format" "$email" "$link" || return 1
    done <<< "$1"
}

show_links() {
    render_links "$1" || warn '操作已生效，链接未完整显示。请用菜单 4 重新查看。' >&2
}

list_users() (
    set -e
    local domain links c
    for c in jq flock; do command -v "$c" >/dev/null || die "缺少 $c，请先选择菜单 1 安装/更新。"; done
    install -d -o root -g root -m 0700 /run/xy
    exec 8>>"$LOCK"
    flock -s -w 10 8 || die '正在更新配置，请稍后查看链接。'
    managed_config
    domain=$(read_domain)
    links=$(collect_links "$CONFIG" "$domain")
    exec 8>&-
    render_links "$links" || die '链接未能完整显示。'
)

uninstall_snapshot() {
    local f
    for f in "$CONFIG" "$DOMAIN_FILE"; do
        if [[ -e $f ]]; then sha256sum -- "$f" || return 1
        else printf 'missing %s\n' "$f"; fi
    done
}

uninstall_all() (
    set -e
    local CONFIRM work before
    before=$(uninstall_snapshot)
    section '彻底卸载'
    if [[ -s $DOMAIN_FILE ]]; then field '当前域名' "$(<"$DOMAIN_FILE")" 35; fi
    warn '将删除 Xray、所有 Xray 用户配置、此脚本管理的证书和 xy 命令。共享的 /root/.acme.sh 保留。'
    ask CONFIRM '确定彻底卸载？[y/N]：'
    [[ $CONFIRM =~ ^[Yy]$ ]] || exit 0
    lock
    [[ $(uninstall_snapshot) == "$before" ]] || die '域名或配置已变化，请重新确认卸载。'
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    # 先下载并校验，避免网络失败后才发现服务已经停止。
    download "$INSTALL_URL" "$work/install-release.sh"
    bash -n "$work/install-release.sh"
    local shared_acme=no
    if [[ -s $DOMAIN_FILE ]]; then
        DOMAIN=$(<"$DOMAIN_FILE")
        domain_valid "$DOMAIN" || die '域名记录无效，停止卸载。'
        select_acme
        if [[ $ACME_BASE == /root/.acme.sh ]]; then shared_acme=yes; fi
    fi
    run_logged bash "$work/install-release.sh" remove --purge
    if [[ $shared_acme == yes ]] &&
       ! "$ACME" --home "$ACME_BASE" --remove -d "$DOMAIN" "${ECC[@]}"; then
        warn '未能停止共享 ACME 环境中的续期，请检查 acme.sh 日志。'
    fi
    rm -f -- /etc/cron.d/xy-acme
    # 固定目录；不删除共享 acme.sh、系统依赖、其他站点或其他 crontab 条目。
    rm -rf -- /usr/local/etc/xray /etc/xray-cert
    rm -f -- /var/log/{xray_cron_error,xy-acme}.log{,.1} /usr/local/bin/xy "$STAMP" \
        /run/xy/acme-{local,shared}.checked
    systemctl daemon-reload
    success '卸载完成。'
)

main() {
    platform
    if [[ ${1:-} == --renew-cron ]]; then
        [[ $# -eq 1 ]] || die '续期任务参数过多。'
        renew_cron
        return $?
    fi
    if [[ ${1:-} == --renew-reload ]]; then
        [[ $# -le 2 ]] || die '续期回调参数过多。'
        renew_reload "${2:-}" >>/var/log/xray_cron_error.log 2>&1
        return $?
    fi
    [[ $# -eq 0 ]] || die '未知参数。'
    [[ -t 0 ]] || die '菜单需要交互终端。请保存脚本后运行，不要通过管道执行。'
    [[ $(readlink -f -- "$0") == "$SCRIPT" ]] || die '请先执行：sudo install -m 0755 xy.sh /usr/local/bin/xy，再运行 sudo xy。'
    if [[ ! -f $CONFIG ]]; then
        install_xray
        pause
    fi
    local CHOICE rc
    while true; do
        show_menu
        ask CHOICE '请选择 [1-8]：'
        case $CHOICE in
            1) install_xray;;
            2) add_user;;
            3) del_user;;
            4) list_users;;
            5) uninstall_all; rc=$?; [[ -f $SCRIPT ]] || return "$rc"; (exit "$rc");;
            6) restart_xray;;
            7) update_domain_cert;;
            8) return 0;;
            *) warn '无效选项，请输入 1–8。'; continue;;
        esac
        rc=$?
        if (( rc != 0 && rc != 1 )) && [[ $CHOICE != 1 ]]; then
            error "操作未完成（退出码 $rc），请查看上方错误。"
        fi
        pause
    done
}

# 可被测试工具 source；正常运行时进入菜单。
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
