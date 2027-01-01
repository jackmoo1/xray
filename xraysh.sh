#!/bin/bash
# Xray-TLS+Web 安裝/管理腳本 (僅支援 Ubuntu 22.04 及以上, amd64/arm64)
# 支援: VLESS+TCP+XTLS-Vision+REALITY / VLESS+XHTTP+TLS / VLESS+XHTTP+TLS(上下行分離)
# Nginx: nginx.org 官方套件庫; php/OpenSSL: Ubuntu 套件庫; Xray: 官方安裝腳本; Cloudreve: 官方發行檔
# 全部使用預先編譯的套件，安全更新透過 apt 取得。本腳本不會自動更新自身。

NGINX_DIR="/etc/nginx"
SITE_CONF="${NGINX_DIR}/xray-web.conf"
CERT_DIR="${NGINX_DIR}/certs"
WEB_ROOT="/var/www/xray-web"
ACME_ROOT="/var/www/acme"
ACME="${HOME}/.acme.sh/acme.sh"
STATE_DIR="/usr/local/etc/xray-web"
STATE="${STATE_DIR}/state"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
CLOUDREVE_DIR="/usr/local/cloudreve"
NEXTCLOUD_MAJOR=35
SYSTEMD_DIR="/etc/systemd/system"
NGINX_RUN="/run/nginx-xray"
XRAY_RUN="/run/xray"
CLOUDREVE_RUN="/run/cloudreve"
PHP_SOCK="/run/php/xray-web.sock"

DOMAIN_REGEX='^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'
UUID_REGEX='^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
URL_REGEX='^https?://[^][:space:]"'\'';{}$#\\[]+$'

#---------------------------------------------------------------- 通用函式
purple() { echo -e "\033[35;1m${*}\033[0m"; }
tyblue() { echo -e "\033[36;1m${*}\033[0m"; }
green()  { echo -e "\033[32;1m${*}\033[0m"; }
yellow() { echo -e "\033[33;1m${*}\033[0m"; }
red()    { echo -e "\033[31;1m${*}\033[0m"; }
die()    { red "$*"; exit 1; }

# prompt 變數名 提示語 (輸入結束時中止，避免無窮迴圈)
prompt() { read -r -p "$2" "$1" || exit 1; }
# choose 變數名 正規表示式
choose()
{
    local answer=""
    while [[ ! "$answer" =~ ^($2)$ ]]; do
        prompt answer "您的選擇是："
    done
    printf -v "$1" '%s' "$answer"
}
ask_if()
{
    local answer=""
    while [ "$answer" != "y" ] && [ "$answer" != "n" ]; do
        tyblue "$1"
        read -r answer || exit 1
    done
    [ "$answer" == "y" ]
}
new_uuid() { cat /proc/sys/kernel/random/uuid; }
unit_exists() { systemctl cat "$1" > /dev/null 2>&1; }
disable_unit() { unit_exists "$1" && systemctl disable --now "$1" > /dev/null 2>&1; return 0; }

#---------------------------------------------------------------- 環境檢查
check_sudo()
{
    [ -z "$SUDO_USER" ] || [ "$SUDO_USER" == "root" ] && return 0
    # 允許 sudo -i / sudo -s / sudo su
    [[ "$SUDO_COMMAND" == */bin/su || "$SUDO_COMMAND" == */bin/su\ * ]] || grep -qxF -- "$SUDO_COMMAND" /etc/shells
}
check_environment()
{
    [ "$EUID" == "0" ] || die "請用root使用者執行此腳本！！"
    check_sudo || die "acme.sh不支援sudo，請使用root使用者執行此腳本"
    [ -r /etc/os-release ] || die "無法辨識系統版本"
    os_id="$(. /etc/os-release; echo "$ID")"
    os_version="$(. /etc/os-release; echo "$VERSION_ID")"
    os_codename="$(. /etc/os-release; echo "$VERSION_CODENAME")"
    [ "$os_id" == "ubuntu" ] && dpkg --compare-versions "$os_version" ge 22.04 || die "僅支援 Ubuntu 22.04 及以上版本"
    arch="$(dpkg --print-architecture)"
    [ "$arch" == "amd64" ] || [ "$arch" == "arm64" ] || die "僅支援 amd64 和 arm64"
    [ -d /run/systemd/system ] || die "僅支援使用systemd的系統！"
}

#---------------------------------------------------------------- 套件
apt_get() { DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confold -o DPkg::Lock::Timeout=300 "$@"; }
install_packages()
{
    apt_get install -y --no-install-recommends "$@" && return 0
    apt_get update
    apt_get -y -f install
    apt_get install -y --no-install-recommends "$@" || die "相依套件安裝失敗：$*"
}
# 解除安裝時封鎖套件庫，防止apt自動安裝替代軟體(不改動系統檔案)
apt_purge()
{
    local empty_dir ret
    empty_dir="$(mktemp -d)" || return 1
    : > "${empty_dir}/sources.list"
    apt_get -o Dir::Etc::SourceList="${empty_dir}/sources.list" -o Dir::Etc::SourceParts="${empty_dir}" -y --allow-change-held-packages purge "$@"
    ret=$?
    rm -rf "$empty_dir"
    return $ret
}
install_base_packages()
{
    green "正在安裝基本相依套件……"
    install_packages ca-certificates curl jq openssl qrencode iproute2 gnupg cron tar bzip2
}

#刪除防火牆和阿里雲盾、騰訊雲盾
uninstall_firewall()
{
    green "正在刪除防火牆……"
    ufw disable > /dev/null 2>&1
    apt_purge firewalld > /dev/null 2>&1
    apt_purge ufw > /dev/null 2>&1
    systemctl disable --now firewalld > /dev/null 2>&1
    green "正在刪除阿里雲盾和騰訊雲盾 (僅對阿里雲和騰訊雲伺服器有效)……"
    {
        #阿里雲盾
        pkill -9 assist_daemon
        rm -rf /usr/local/share/assist-daemon
        systemctl disable --now CmsGoAgent
        systemctl stop cloudmonitor
        [ -x /etc/rc.d/init.d/cloudmonitor ] && /etc/rc.d/init.d/cloudmonitor remove
        rm -rf /usr/local/cloudmonitor /etc/systemd/system/CmsGoAgent.service
        #aliyun-assist
        systemctl disable --now AssistDaemon
        systemctl disable --now aliyun
        apt_purge aliyun-assist
        rm -rf /usr/local/share/aliyun-assist /usr/sbin/aliyun_installer /usr/sbin/aliyun-service /usr/sbin/aliyun-service.backup
        rm -rf /etc/systemd/system/aliyun.service /etc/systemd/system/AssistDaemon.service
        #AliYunDun aegis
        pkill -9 AliYunDunUpdate
        pkill -9 AliYunDun
        pkill -9 AliHids
        [ -x /etc/init.d/aegis ] && /etc/init.d/aegis uninstall
        rm -rf /usr/local/aegis /etc/init.d/aegis /etc/rc[2-5].d/S80aegis
        #騰訊雲盾
        if [ -d /usr/local/qcloud ]; then
            /usr/local/qcloud/stargate/admin/uninstall.sh
            /usr/local/qcloud/YunJing/uninst.sh
            /usr/local/qcloud/monitor/barad/admin/uninstall.sh
            systemctl disable --now YDService
            systemctl disable --now tat_agent
            rm -rf /lib/systemd/system/YDService.service /etc/systemd/system/tat_agent.service
            [ -f /etc/rc.local ] && sed -i '\#/usr/local/qcloud#d' /etc/rc.local
            find /etc/udev/rules.d -iname "*qcloud*" -delete
            local name
            for name in watchdog.sh secu-tcs-agent YDService YDLive sgagent tat_agent barad_agent; do
                pkill -9 "$name"
            done
            pkill -9 -f /usr/local/qcloud
            rm -rf /usr/local/qcloud /usr/local/sa /usr/local/yd.socket.client /usr/local/yd.socket.server
            mkdir -p /usr/local/qcloud/action/login_banner.sh /usr/local/qcloud/action/action.sh
            crontab -l | sed "/qcloud/d" | crontab -
        fi
        #華為雲
        rm -rf /CloudResetPwdUpdateAgent /etc/init.d/HSSInstall /usr/local/uniagent
        pkill -9 uniagent
        systemctl daemon-reload
    } > /dev/null 2>&1
}

#啟用Linux核心原生BBR + fq
enable_bbr()
{
    modprobe tcp_bbr 2> /dev/null
    modprobe sch_fq 2> /dev/null
    if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2> /dev/null; then
        red "目前核心沒有提供bbr (常見原因：OpenVZ/LXC等容器無法修改核心參數)"
        return 1
    fi
    [ -f /etc/sysctl.conf ] && sed -i '/^[ \t]*net\.core\.default_qdisc[ \t]*=/d;/^[ \t]*net\.ipv4\.tcp_congestion_control[ \t]*=/d' /etc/sysctl.conf
    printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' > /etc/sysctl.d/99-xray-bbr.conf
    printf 'tcp_bbr\nsch_fq\n' > /etc/modules-load.d/xray-bbr.conf
    sysctl -p /etc/sysctl.d/99-xray-bbr.conf > /dev/null 2>&1
    local dev
    dev="$(ip route show default 2> /dev/null | awk '/default/ {print $5; exit}')"
    [ -n "$dev" ] && tc qdisc replace dev "$dev" root fq 2> /dev/null
    if [ "$(sysctl -n net.ipv4.tcp_congestion_control 2> /dev/null)" == "bbr" ]; then
        green "原生BBR已啟用！"
        [ "$(sysctl -n net.core.default_qdisc 2> /dev/null)" == "fq" ] || yellow "提示：目前核心未能啟用fq佇列，BBR仍可使用"
    else
        red "啟用BBR失敗"
        return 1
    fi
}

#---------------------------------------------------------------- 狀態儲存
STATE_SCALARS=(mode port uuid xhttp_path sni private_key public_key short_id up_domain down_domain)
STATE_ARRAYS=(domains www pretends)
# mode: reality_own | reality_other | xhttp | xhttp_split
reset_state()
{
    local v
    for v in "${STATE_SCALARS[@]}"; do printf -v "$v" '%s' ""; done
    domains=() www=() pretends=()
}
save_state()
{
    mkdir -p "$STATE_DIR"
    (
        umask 077
        {
            for v in "${STATE_SCALARS[@]}"; do printf '%s=%q\n' "$v" "${!v}"; done
            for v in "${STATE_ARRAYS[@]}"; do
                declare -n list="$v"
                printf '%s=(' "$v"
                [ ${#list[@]} -gt 0 ] && printf ' %q' "${list[@]}"
                printf ' )\n'
                unset -n list
            done
        } > "${STATE}.tmp" && mv "${STATE}.tmp" "$STATE"
    )
}
load_state()
{
    reset_state
    [ -f "$STATE" ] && . "$STATE"
}
is_installed() { [ -f "$STATE" ] && [ -x /usr/local/bin/xray ]; }
legacy_installed() { [ -e /usr/local/nginx ] || [ -e /usr/local/php ]; }
uses_web() { [ "$mode" != "reality_other" ]; }
uses_pretend()
{
    local p
    for p in "${pretends[@]}"; do [ "$p" == "$1" ] && return 0; done
    return 1
}
# 第i個網域的存取網域
primary_name() { [ "${www[$1]}" == "1" ] && echo "www.${domains[$1]}" || echo "${domains[$1]}"; }
all_names()
{
    local i
    for i in "${!domains[@]}"; do
        primary_name "$i"
        [ "${www[$i]}" == "1" ] && echo "${domains[$i]}"
    done
}
domain_exists() { all_names | grep -qxF -e "$1" -e "www.$1"; }
listen_port() { [[ "$mode" == reality_* ]] && echo "$port" || echo 443; }

#---------------------------------------------------------------- 讀取使用者輸入
read_mode()
{
    local c
    tyblue "\n---------------------請選擇傳輸協定---------------------"
    tyblue " 1. VLESS + TCP + XTLS-Vision + REALITY (不走CDN，純直連、高隱蔽)"
    tyblue " 2. VLESS + XHTTP + TLS (過CDN，上下行不分離)"
    tyblue " 3. VLESS + XHTTP + TLS (過CDN，上下行分離)"
    choose c '1|2|3'
    case $c in
        2) mode=xhttp ;;
        3) mode=xhttp_split ;;
        1)
            tyblue "\n------------------ REALITY 偽裝網域類型 ------------------"
            tyblue " 1. 使用自己的網域 (安裝Nginx、申請憑證，需要解析到本伺服器)"
            tyblue " 2. 使用他人的網域 (只安裝Xray，不需要網域和憑證)"
            choose c '1|2'
            [ "$c" == "1" ] && mode=reality_own || mode=reality_other
            read_port
            ;;
    esac
}
read_port()
{
    local input
    while true; do
        prompt input "REALITY監聽連接埠(預設443)："
        input="${input:-443}"
        [[ "$input" =~ ^[0-9]{1,5}$ ]] && ((10#$input >= 1 && 10#$input <= 65535)) || { red "連接埠必須是1-65535之間的數字！"; continue; }
        input=$((10#$input))
        [ "$mode" == "reality_own" ] && [ "$input" -eq 80 ] && { red "80連接埠需要用於申請憑證，請換一個連接埠！"; continue; }
        break
    done
    [ "$input" -ne 443 ] && yellow "注意：REALITY監聽非443連接埠會增加伺服器IP被封鎖的風險"
    port="$input"
}
check_reality_dest()
{
    local out
    green "正在檢查偽裝網域 $1 ……"
    out="$(echo | timeout 15 openssl s_client -connect "$1:443" -servername "$1" -tls1_3 -alpn h2,http/1.1 2> /dev/null)"
    if grep -qi 'TLSv1\.3' <<< "$out" && grep -qi 'ALPN protocol: h2' <<< "$out"; then
        green "檢查通過(TLS 1.3 + h2)"
        return 0
    fi
    yellow "該網域無法連線，或不支援 TLS 1.3 / HTTP/2，可能不適合作為偽裝網域"
    ask_if "是否仍然使用該網域？(y/n)"
}
read_reality_sni()
{
    local d
    tyblue "\n請輸入要偽裝成的網站網域 (需支援TLS1.3和h2，如 www.microsoft.com)"
    while true; do
        prompt d "偽裝網域(不帶http://和連接埠)："
        d="${d,,}"
        [[ ${#d} -le 253 && "$d" =~ $DOMAIN_REGEX ]] || { red "網域格式不正確！"; continue; }
        check_reality_dest "$d" && break
    done
    sni="$d"
}
read_reality_security()
{
    local c input
    uuid="" private_key="" short_id=""
    tyblue "\n------------------ REALITY 安全參數 ------------------"
    tyblue " 1. 全部自動產生 (推薦)"
    tyblue " 2. 自訂 (UUID、私鑰、shortId，任意一項留空則自動產生)"
    choose c '1|2'
    if [ "$c" == "2" ]; then
        while true; do
            prompt input "UUID："
            [[ -z "$input" || "$input" =~ $UUID_REGEX ]] && break
            red "UUID格式不正確！"
        done
        uuid="${input,,}"
        while true; do
            prompt input "x25519私鑰(43位)："
            [[ -z "$input" || "$input" =~ ^[A-Za-z0-9_-]{43}$ ]] && break
            red "私鑰格式不正確！"
        done
        private_key="$input"
        while true; do
            prompt input "shortId(2-16位十六進位且長度為偶數)："
            [[ -z "$input" || "$input" =~ ^([0-9a-fA-F]{2}){1,8}$ ]] && break
            red "shortId格式不正確！"
        done
        short_id="${input,,}"
    fi
    uuid="${uuid:-$(new_uuid)}"
}
# 讀取偽裝網站類型到變數 pretend。引數: 是否允許Cloudreve(0/1)
read_pretend()
{
    local c url
    while true; do
        tyblue "\n------------------------------請選擇偽裝網站頁面------------------------------"
        green  " 1. Cloudreve (個人網路硬碟，推薦)"
        green  " 2. Nextcloud (個人網路硬碟，需安裝php，記憶體建議>=1G，需要Ubuntu 24.04+)"
        tyblue " 3. 403頁面"
        red    " 4. 自訂靜態網站"
        red    " 5. 自訂反向代理網頁"
        choose c '1|2|3|4|5'
        case $c in
            1) [ "$1" == "1" ] || { red "Cloudreve只能用於一個網域，且不能用於上下行分離的網域！"; continue; } ;;
            2) dpkg --compare-versions "$os_version" ge 24.04 || { red "Nextcloud需要 Ubuntu 24.04 及以上版本"; continue; } ;;
            5)
                url=""
                while [[ ! "$url" =~ $URL_REGEX ]]; do
                    prompt url "反向代理網址(如 https://v.qq.com)："
                done
                c="$url"
                ;;
        esac
        break
    done
    pretend="$c"
}
# 讀取一個網域到變數 new_domain。引數: 最大長度
read_domain_name()
{
    local d
    while true; do
        prompt d "請輸入網域："
        d="${d,,}"
        [ -z "$d" ] && continue
        [[ "$d" =~ $DOMAIN_REGEX ]] || { red "網域格式不正確(不要帶http://、連接埠或路徑)！"; continue; }
        [ ${#d} -le "$1" ] || { red "網域過長！"; continue; }
        domain_exists "$d" && { red "網域已存在！"; continue; }
        break
    done
    new_domain="$d"
}
# 讀取網域和偽裝類型，加入網域清單
read_domain_entry()
{
    local c allow_cloudreve=1
    uses_pretend 1 && allow_cloudreve=0
    tyblue "\n--------------------請選擇網域解析情況--------------------"
    tyblue " 1. 主網域 和 www.主網域 都解析到此伺服器上 (推薦)"
    tyblue " 2. 僅某個特定網域解析到此伺服器上"
    choose c '1|2'
    while true; do
        if [ "$c" == "1" ]; then
            tyblue "請輸入主網域(前面不帶www.)"
            read_domain_name 42
            [[ "$new_domain" == www.* ]] && { red "網域前面不要帶www！"; continue; }
        else
            read_domain_name 46
        fi
        ask_if "您輸入的網域是\"$new_domain\"，確認嗎？(y/n)" && break
    done
    read_pretend "$allow_cloudreve"
    domains+=("$new_domain")
    [ "$c" == "1" ] && www+=(1) || www+=(0)
    pretends+=("$pretend")
}
# 讀取上行/下行網域，加入網域清單(兩者共用偽裝網站類型)
read_split_domains()
{
    local up
    tyblue "\n------------------XHTTP 上下行分離：設定上行/下行網域------------------"
    green  " 兩個網域必須不同且都解析到此伺服器，可以是同一根網域下的子網域，可分別接入不同CDN"
    while true; do
        tyblue "上行網域："
        read_domain_name 46
        up="$new_domain"
        tyblue "下行網域："
        while true; do
            read_domain_name 46
            [ "$new_domain" != "$up" ] && break
            red "下行網域不能與上行網域相同！"
        done
        ask_if "上行網域是\"$up\"，下行網域是\"$new_domain\"，確認嗎？(y/n)" && break
    done
    read_pretend 0
    up_domain="$up" down_domain="$new_domain"
    domains+=("$up_domain" "$down_domain")
    www+=(0 0)
    pretends+=("$pretend" "$pretend")
}

#---------------------------------------------------------------- Xray
#(不使用 bash -c "$(curl ...)"：curl失敗時它會得到空腳本並回傳成功)
run_xray_install_script()
{
    local script ret
    script="$(mktemp)" || return 1
    if ! curl -fsSL --retry 3 -o "$script" https://github.com/XTLS/Xray-install/raw/main/install-release.sh || [ ! -s "$script" ]; then
        rm -f "$script"
        return 1
    fi
    bash "$script" "$@"
    ret=$?
    rm -f "$script"
    return $ret
}
install_xray()
{
    green "正在安裝/更新Xray(最新穩定版)……"
    run_xray_install_script install --without-geodata --without-logfiles || run_xray_install_script install --without-geodata --without-logfiles || return 1
    # 保留官方預設的非root執行使用者；RuntimeDirectory用於存放XHTTP的unix socket
    mkdir -p "${SYSTEMD_DIR}/xray.service.d"
    rm -f "${SYSTEMD_DIR}/xray.service.d/99-xray-tls-web-setup.conf"
    cat > "${SYSTEMD_DIR}/xray.service.d/99-xray-web.conf" <<EOF
[Service]
RuntimeDirectory=xray
RuntimeDirectoryMode=0755
ExecStartPre=-/bin/rm -f ${XRAY_RUN}/xhttp.sock
EOF
    systemctl daemon-reload
}
# 相容新舊版本輸出: "Private key/Public key" 與 "PrivateKey/Password (PublicKey)"
parse_x25519()
{
    if [ "$1" == "private" ]; then
        sed -n 's/^[Pp]rivate[ ]*[Kk]ey:[ ]*//p' | head -n 1 | tr -d ' \r'
    else
        grep -iE '^(public[ ]*key|password)' | head -n 1 | sed 's/^[^:]*:[ ]*//' | tr -d ' \r'
    fi
}
generate_reality_keys()
{
    local out
    if [ -z "$private_key" ]; then
        out="$(xray x25519)" || return 1
        private_key="$(parse_x25519 private <<< "$out")"
    else
        out="$(xray x25519 -i "$private_key")" || return 1
    fi
    public_key="$(parse_x25519 public <<< "$out")"
    short_id="${short_id:-$(openssl rand -hex 8)}"
    [[ "$private_key" =~ ^[A-Za-z0-9_-]{43}$ && "$public_key" =~ ^[A-Za-z0-9_-]{43}$ ]]
}
# 輸出 Xray 伺服器端設定
xray_config()
{
    local inbound dest names
    if [[ "$mode" == reality_* ]]; then
        if [ "$mode" == "reality_own" ]; then
            dest="${NGINX_RUN}/reality.sock"
            names="$(all_names | jq -R . | jq -s .)"
        else
            dest="${sni}:443"
            names="$(jq -n --arg s "$sni" '[$s]')"
        fi
        inbound="$(jq -n --argjson port "$port" --arg id "$uuid" --arg dest "$dest" --argjson names "$names" --arg key "$private_key" --arg sid "$short_id" '{
            port: $port,
            protocol: "vless",
            settings: {clients: [{id: $id, flow: "xtls-rprx-vision"}], decryption: "none"},
            streamSettings: {network: "raw", security: "reality",
                realitySettings: {show: false, target: $dest, xver: 0, serverNames: $names, privateKey: $key, shortIds: [$sid]}},
            sniffing: {enabled: true, destOverride: ["http", "tls", "quic"]}
        }')"
    else
        inbound="$(jq -n --arg listen "${XRAY_RUN}/xhttp.sock,0666" --arg id "$uuid" --arg path "$xhttp_path" '{
            listen: $listen,
            protocol: "vless",
            settings: {clients: [{id: $id}], decryption: "none"},
            sniffing: {enabled: true},
            streamSettings: {network: "xhttp", xhttpSettings: {path: $path, mode: "auto"}}
        }')"
    fi
    jq -n --argjson inbound "$inbound" '{
        log: {loglevel: "none"},
        inbounds: [$inbound],
        routing: {rules: [{type: "field", protocol: ["bittorrent"], outboundTag: "blocked"}]},
        outbounds: [{protocol: "freedom"}, {protocol: "freedom", tag: "blocked", settings: {firewall: [{action: "block"}]}}]
    }'
}

#---------------------------------------------------------------- Nginx
install_nginx()
{
    # Ubuntu自帶的nginx與官方套件衝突
    if dpkg -s nginx-common 2> /dev/null | grep -q 'install ok installed'; then
        yellow "偵測到系統已安裝Ubuntu版Nginx，它與本腳本衝突"
        ask_if "是否解除安裝？(y/n)" || exit 0
        # 只解除安裝實際已安裝的套件(對不存在的套件名稱使用apt會整批失敗)
        local pkgs
        mapfile -t pkgs < <(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 'nginx*' 'libnginx*' 2> /dev/null | awk '$1 == "ii" {print $2}')
        apt_purge "${pkgs[@]}" || die "解除安裝失敗"
    fi
    if [ ! -f /etc/apt/sources.list.d/nginx.list ]; then
        green "正在新增Nginx官方套件庫……"
        local key
        key="$(mktemp)"
        curl -fsSL --retry 3 -o "$key" https://nginx.org/keys/nginx_signing.key && [ -s "$key" ] || die "下載Nginx簽章金鑰失敗"
        gpg --dearmor --yes -o /usr/share/keyrings/nginx-archive-keyring.gpg "$key" || die "匯入Nginx簽章金鑰失敗"
        rm -f "$key"
        echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] https://nginx.org/packages/ubuntu ${os_codename} nginx" > /etc/apt/sources.list.d/nginx.list
        printf 'Package: *\nPin: origin nginx.org\nPin: release o=nginx\nPin-Priority: 900\n' > /etc/apt/preferences.d/99nginx
    fi
    # 索引下載失敗時apt會悄悄改裝Ubuntu版Nginx(版本舊，設定不相容)，這裡必須確認來源
    local i
    for i in 1 2 3; do
        apt_get update
        apt-cache policy nginx 2> /dev/null | grep -qF 'https://nginx.org/packages/ubuntu' && break
        [ "$i" == "3" ] && die "無法從nginx.org套件庫取得套件清單，請檢查網路後重新執行"
        sleep 3
    done
    install_packages nginx
    mkdir -p "${SYSTEMD_DIR}/nginx.service.d"
    cat > "${SYSTEMD_DIR}/nginx.service.d/xray-web.conf" <<EOF
[Service]
RuntimeDirectory=nginx-xray
RuntimeDirectoryMode=0755
ExecStartPre=-/bin/rm -f ${NGINX_RUN}/reality.sock
EOF
    systemctl daemon-reload
}
nginx_main_config()
{
    cat <<EOF
user www-data;
worker_processes auto;
error_log /var/log/nginx/error.log warn;
pid /run/nginx.pid;
events {
    worker_connections 1024;
}
http {
    include ${NGINX_DIR}/mime.types;
    default_type application/octet-stream;
    server_names_hash_bucket_size 128;
    server_tokens off;
    sendfile on;
    keepalive_timeout 65;
    map \$arg_v \$asset_immutable {
        "" "";
        default ", immutable";
    }
    include ${SITE_CONF};
}
EOF
}
# 參照 Nextcloud 官方 nginx 設定
nextcloud_nginx_config()
{
    cat <<EOF
    client_max_body_size 0;
    client_body_timeout 300s;
    client_body_buffer_size 512k;
    fastcgi_buffers 64 4K;
    gzip on;
    gzip_vary on;
    gzip_comp_level 4;
    gzip_min_length 256;
    gzip_proxied expired no-cache no-store private no_last_modified no_etag auth;
    gzip_types application/atom+xml text/javascript application/javascript application/json application/ld+json application/manifest+json application/rss+xml application/vnd.geo+json application/vnd.ms-fontobject application/wasm application/x-font-ttf application/x-web-app-manifest+json application/xhtml+xml application/xml font/opentype image/bmp image/svg+xml image/x-icon text/cache-manifest text/css text/plain text/vcard text/vnd.rim.location.xloc text/vtt text/x-component text/x-cross-domain-policy;
    add_header Referrer-Policy "no-referrer" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Permitted-Cross-Domain-Policies "none" always;
    add_header X-Robots-Tag "noindex, nofollow" always;
    fastcgi_hide_header X-Powered-By;
    include ${NGINX_DIR}/mime.types;
    types { text/javascript mjs; }
    index index.php index.html /index.php\$request_uri;
    location = / {
        if (\$http_user_agent ~ ^DavClnt) { return 302 /remote.php/webdav/\$is_args\$args; }
    }
    location = /robots.txt { allow all; log_not_found off; access_log off; }
    location ^~ /.well-known {
        location = /.well-known/carddav { return 301 https://\$http_host/remote.php/dav/; }
        location = /.well-known/caldav  { return 301 https://\$http_host/remote.php/dav/; }
        location /.well-known/acme-challenge { try_files \$uri \$uri/ =404; }
        location /.well-known/pki-validation { try_files \$uri \$uri/ =404; }
        return 301 https://\$http_host/index.php\$request_uri;
    }
    location ~ ^/(?:build|tests|config|lib|3rdparty|templates|data)(?:\$|/) { return 404; }
    location ~ ^/(?:\.|autotest|occ|issue|indie|db_|console) { return 404; }
    location ~ ^/(?:composer\.(?:json|lock)|package(?:-lock)?\.json|core/shipped\.json)\$ { return 404; }
    location ~ \.php(?:\$|/) {
        rewrite ^/(?!index|remote|public|cron|status|ocs\/v[12]|ocs-provider\/.+|core\/ajax\/update|updater\/.+|.+\/richdocumentscode(_arm64)?\/proxy) /index.php\$request_uri;
        fastcgi_split_path_info ^(.+?\.php)(/.*)\$;
        set \$path_info \$fastcgi_path_info;
        try_files \$fastcgi_script_name =404;
        include ${NGINX_DIR}/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param PATH_INFO \$path_info;
        fastcgi_param REMOTE_ADDR 127.0.0.1;
        fastcgi_param HTTPS on;
        fastcgi_param modHeadersAvailable true;
        fastcgi_param front_controller_active true;
        fastcgi_pass unix:${PHP_SOCK};
        fastcgi_intercept_errors on;
        fastcgi_request_buffering on;
        fastcgi_read_timeout 24h;
        fastcgi_max_temp_file_size 0;
    }
    location ~ \.(?:css|js|mjs|svg|gif|ico|jpg|png|webp|wasm|tflite|map|ogg|flac|mp4|webm)\$ {
        try_files \$uri /index.php\$request_uri;
        add_header Cache-Control "public, max-age=15778463\$asset_immutable";
        add_header Referrer-Policy "no-referrer" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-Frame-Options "SAMEORIGIN" always;
        add_header X-Permitted-Cross-Domain-Policies "none" always;
        add_header X-Robots-Tag "noindex, nofollow" always;
        access_log off;
    }
    location ~ \.(otf|woff2?)\$ {
        try_files \$uri /index.php\$request_uri;
        expires 7d;
        access_log off;
    }
    location /remote { return 301 https://\$http_host/remote.php\$request_uri; }
    location / { try_files \$uri \$uri/ /index.php\$request_uri; }
EOF
}
# 系統啟用了IPv6時才監聽[::]，否則Nginx無法啟動。引數: 連接埠和listen選項
listen6() { [ -e /proc/net/if_inet6 ] && echo "    listen [::]:$*;"; return 0; }
# 80連接埠: 憑證驗證 + 轉址HTTPS。引數: 轉址連接埠後綴
http_config()
{
    local names="" suffix="$1" first i
    # 僅主存取網域；裸網域由下面單獨的server轉址到www
    for i in "${!domains[@]}"; do names+="$(primary_name "$i") "; done
    first="$(primary_name 0)"
    cat <<EOF
server {
    listen 80 default_server;
$(listen6 80 default_server)
    location ^~ /.well-known/acme-challenge/ { root ${ACME_ROOT}; }
    location / { return 301 https://${first}${suffix}; }
}
server {
    listen 80;
$(listen6 80)
    server_name ${names};
    location ^~ /.well-known/acme-challenge/ { root ${ACME_ROOT}; }
    location / { return 301 https://\$host${suffix}\$request_uri; }
}
EOF
    for i in "${!domains[@]}"; do
        [ "${www[$i]}" == "1" ] || continue
        cat <<EOF
server {
    listen 80;
$(listen6 80)
    server_name ${domains[$i]};
    location ^~ /.well-known/acme-challenge/ { root ${ACME_ROOT}; }
    location / { return 301 https://www.\$host${suffix}\$request_uri; }
}
EOF
    done
}
# 一個HTTPS虛擬主機的公共部分。引數: 網域序號 [default_server]
tls_server_head()
{
    echo "server {"
    if [ "$mode" == "reality_own" ]; then
        echo "    listen unix:${NGINX_RUN}/reality.sock ssl $2;"
    else
        echo "    listen 443 ssl $2;"
        listen6 443 ssl $2
    fi
    cat <<EOF
    http2 on;
    ssl_certificate ${CERT_DIR}/${domains[$1]}.cer;
    ssl_certificate_key ${CERT_DIR}/${domains[$1]}.key;
    ssl_protocols TLSv1.2 TLSv1.3;
EOF
}
site_config()
{
    local i suffix=""
    [ "$mode" == "reality_own" ] && [ "$port" != "443" ] && suffix=":${port}"
    http_config "$suffix"
    tls_server_head 0 default_server
    echo "    return 301 https://$(primary_name 0)${suffix};"
    echo "}"
    for i in "${!domains[@]}"; do
        if [ "${www[$i]}" == "1" ]; then
            tls_server_head "$i"
            echo "    server_name ${domains[$i]};"
            echo "    return 301 https://www.\$host${suffix}\$request_uri;"
            echo "}"
        fi
        tls_server_head "$i"
        echo "    server_name $(primary_name "$i");"
        echo "    add_header Strict-Transport-Security \"max-age=63072000; includeSubdomains; preload\" always;"
        if [[ "$mode" == xhttp* ]]; then
            cat <<EOF
    location ^~ ${xhttp_path}/ {
        client_max_body_size 0;
        client_body_buffer_size 1m;
        client_body_timeout 24h;
        keepalive_timeout 24h;
        send_timeout 24h;
        grpc_read_timeout 24h;
        grpc_send_timeout 24h;
        lingering_close always;
        lingering_time 24h;
        lingering_timeout 24h;
        grpc_pass grpc://unix:${XRAY_RUN}/xhttp.sock;
    }
EOF
        fi
        case "${pretends[$i]}" in
            1)
                cat <<EOF
    location / {
        proxy_set_header X-Forwarded-For 127.0.0.1;
        proxy_set_header Host \$http_host;
        proxy_redirect off;
        proxy_pass http://unix:${CLOUDREVE_RUN}/cloudreve.sock;
        client_max_body_size 0;
    }
EOF
                ;;
            2)
                echo "    root ${WEB_ROOT}/${domains[$i]};"
                nextcloud_nginx_config
                ;;
            3) echo "    location / { return 403; }" ;;
            4) echo "    root ${WEB_ROOT}/${domains[$i]};" ;;
            *)
                cat <<EOF
    location / {
        proxy_pass ${pretends[$i]};
        proxy_set_header referer "${pretends[$i]}";
        proxy_ssl_server_name on;
    }
EOF
                ;;
        esac
        echo "}"
    done
}

#---------------------------------------------------------------- 憑證
install_acme()
{
    [ -x "$ACME" ] && return 0
    green "正在安裝acme.sh……"
    if ! curl -fsSL https://get.acme.sh | sh || [ ! -e "$ACME" ]; then
        local dir
        dir="$(mktemp -d)"
        curl -fsSL --retry 3 -o "${dir}/acme.sh" https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh && (cd "$dir" && sh ./acme.sh --install)
        rm -rf "$dir"
        [ -e "$ACME" ] || die "安裝acme.sh失敗"
    fi
    "$ACME" --set-default-ca --server letsencrypt
    "$ACME" --register-account --server zerossl -m "my@example.com" || true
}
remove_cert()
{
    [ -x "$ACME" ] && "$ACME" --remove -d "$1" --ecc > /dev/null 2>&1
    rm -rf "${HOME}/.acme.sh/$1_ecc" "${CERT_DIR}/$1.cer" "${CERT_DIR}/$1.key"
}
# 確保80連接埠能回應憑證驗證
start_acme_web()
{
    mkdir -p "$ACME_ROOT" "$CERT_DIR" "$NGINX_RUN"
    grep -qF "$ACME_ROOT" "$SITE_CONF" 2> /dev/null && systemctl -q is-active nginx && return 0
    nginx_main_config > "${NGINX_DIR}/nginx.conf"
    http_config "" > "$SITE_CONF"
    systemctl enable nginx > /dev/null 2>&1
    systemctl restart nginx || die "Nginx啟動失敗，請查看: journalctl -u nginx -n 30"
}
get_cert()
{
    local d="${domains[$1]}" args ca ret ok=0
    args=(-d "$d")
    [ "${www[$1]}" == "1" ] && args+=(-d "www.$d")
    for ca in letsencrypt zerossl; do
        green "正在向 ${ca} 申請 ${d} 的憑證……"
        "$ACME" --issue "${args[@]}" -w "$ACME_ROOT" -k ec-384 --server "$ca"
        ret=$?
        # 2 表示憑證已存在且未到續期時間
        [ $ret -eq 0 ] || [ $ret -eq 2 ] && { ok=1; break; }
        rm -rf "${HOME}/.acme.sh/${d}_ecc"
    done
    [ $ok -eq 1 ] && "$ACME" --installcert -d "$d" --ecc --key-file "${CERT_DIR}/$d.key" --fullchain-file "${CERT_DIR}/$d.cer" --reloadcmd "systemctl try-reload-or-restart nginx" && return 0
    red "網域\"$d\"憑證申請失敗！請檢查：1.網域解析是否正確  2.服務供應商安全群組/防火牆是否放行80連接埠"
    return 1
}
# 引數: 網域序號...
get_certs()
{
    install_acme
    start_acme_web
    local i
    for i in "$@"; do
        get_cert "$i" || return 1
    done
}

#---------------------------------------------------------------- php / Nextcloud / Cloudreve
ensure_php()
{
    dpkg --compare-versions "$os_version" ge 24.04 || die "Nextcloud需要 Ubuntu 24.04 及以上版本"
    green "正在安裝/設定php……"
    install_packages php-fpm php-cli php-gd php-curl php-mbstring php-xml php-zip php-intl php-gmp php-bcmath php-bz2 php-sqlite3 php-mysql php-pgsql php-imagick
    local ver cpu timezone
    ver="$(php -r 'echo PHP_MAJOR_VERSION,".",PHP_MINOR_VERSION;')"
    cpu="$(nproc)"
    timezone="$(cat /etc/timezone 2> /dev/null)"
    cat > "/etc/php/${ver}/fpm/pool.d/xray-web.conf" <<EOF
[xray-web]
user = www-data
group = www-data
listen = ${PHP_SOCK}
listen.owner = www-data
listen.group = www-data
pm = dynamic
pm.max_children = $((16 * cpu))
pm.start_servers = ${cpu}
pm.min_spare_servers = ${cpu}
pm.max_spare_servers = $((16 * cpu))
env[PATH] = /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EOF
    cat > "/etc/php/${ver}/fpm/conf.d/99-xray-web.ini" <<EOF
date.timezone=${timezone:-UTC}
memory_limit=-1
post_max_size=0
upload_max_filesize=100G
max_file_uploads=50000
max_execution_time=0
max_input_time=0
output_buffering=0
EOF
    mkdir -p "$STATE_DIR"
    touch "${STATE_DIR}/php_installed"
    systemctl enable "php${ver}-fpm" > /dev/null 2>&1
    systemctl restart "php${ver}-fpm" || die "php-fpm啟動失敗"
}
php_unit()
{
    local f
    for f in /etc/php/*/fpm/pool.d/xray-web.conf; do
        [ -e "$f" ] && f="${f#/etc/php/}" && echo "php${f%%/*}-fpm"
    done
}
install_nextcloud()
{
    local dir="${WEB_ROOT}/$1" tmp
    tmp="$(mktemp -d)"
    green "正在下載Nextcloud ${NEXTCLOUD_MAJOR}……"
    curl -fL --retry 3 -o "${tmp}/nextcloud.tar.bz2" "https://download.nextcloud.com/server/releases/latest-${NEXTCLOUD_MAJOR}.tar.bz2" && tar -xjf "${tmp}/nextcloud.tar.bz2" -C "$tmp" || { rm -rf "$tmp"; die "下載/解壓縮Nextcloud失敗"; }
    mkdir -p "$WEB_ROOT"
    rm -rf "$dir"
    mv "${tmp}/nextcloud" "$dir"
    rm -rf "$tmp"
    chown -R www-data:www-data "$dir"
}
update_cloudreve()
{
    local ver tmp
    ver="$(curl -fsSIL -m 30 -o /dev/null -w '%{url_effective}' https://github.com/cloudreve/cloudreve/releases/latest | sed 's#.*/tag/##')"
    [[ "$ver" =~ ^4\.[0-9]+\.[0-9]+$ ]] || die "取得Cloudreve版本失敗(或主版本已變化)：$ver"
    green "正在安裝/更新Cloudreve ${ver}……"
    tmp="$(mktemp -d)"
    curl -fL --retry 3 -o "${tmp}/cloudreve.tar.gz" "https://github.com/cloudreve/cloudreve/releases/download/${ver}/cloudreve_${ver}_linux_${arch}.tar.gz" && tar -xzf "${tmp}/cloudreve.tar.gz" -C "$tmp" cloudreve || { rm -rf "$tmp"; die "下載/解壓縮Cloudreve失敗"; }
    unit_exists cloudreve && systemctl stop cloudreve
    mkdir -p "${CLOUDREVE_DIR}/data"
    install -m 755 "${tmp}/cloudreve" "${CLOUDREVE_DIR}/cloudreve"
    rm -rf "$tmp"
    [ -f "${CLOUDREVE_DIR}/data/conf.ini" ] || cat > "${CLOUDREVE_DIR}/data/conf.ini" <<EOF
[System]
Mode = master
Debug = false

[UnixSocket]
Listen = ${CLOUDREVE_RUN}/cloudreve.sock
EOF
    chown -R www-data:www-data "$CLOUDREVE_DIR"
    chmod 700 "$CLOUDREVE_DIR"
    cat > "${SYSTEMD_DIR}/cloudreve.service" <<EOF
[Unit]
Description=Cloudreve
After=network.target

[Service]
User=www-data
Group=www-data
WorkingDirectory=${CLOUDREVE_DIR}
RuntimeDirectory=cloudreve
ExecStartPre=-/bin/rm -f ${CLOUDREVE_RUN}/cloudreve.sock
ExecStart=${CLOUDREVE_DIR}/cloudreve server
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}
remove_cloudreve()
{
    disable_unit cloudreve
    rm -rf "$CLOUDREVE_DIR" "${SYSTEMD_DIR}/cloudreve.service"
    systemctl daemon-reload
}
# 按偽裝類型準備第i個網站
setup_site()
{
    case "${pretends[$1]}" in
        1) [ -x "${CLOUDREVE_DIR}/cloudreve" ] || update_cloudreve ;;
        2)
            ensure_php
            install_nextcloud "${domains[$1]}"
            ;;
        4) mkdir -p "${WEB_ROOT}/${domains[$1]}" ;;
    esac
}
site_hint()
{
    local url="https://$(primary_name "$1")"
    [ "$mode" == "reality_own" ] && [ "$port" != "443" ] && url+=":${port}"
    case "${pretends[$1]}" in
        1)
            yellow "請立即開啟 ${url} 註冊帳號 —— 第一個註冊的帳號即為管理員！"
            yellow "然後進入管理面板：修改網站URL為 ${url}，並關閉新使用者註冊"
            ;;
        2) yellow "請儘快開啟 ${url} 完成Nextcloud初始化(資料庫選擇SQLite)" ;;
        4) tyblue "請在 ${WEB_ROOT}/${domains[$1]} 放置您的網站檔案" ;;
    esac
}
# Cloudreve初始化需要一點時間，等socket就緒後再繼續(否則存取會得到502)
wait_cloudreve()
{
    local i
    for ((i = 0; i < 150; i++)); do
        [ -S "${CLOUDREVE_RUN}/cloudreve.sock" ] && return 0
        sleep 0.2
    done
    yellow "Cloudreve尚未就緒，請查看: journalctl -u cloudreve -n 30"
}
# 按目前設定啟停 php/Cloudreve
sync_services()
{
    local unit
    if uses_web && uses_pretend 1; then
        systemctl enable cloudreve > /dev/null 2>&1
        systemctl restart cloudreve
        wait_cloudreve
    else
        disable_unit cloudreve
    fi
    unit="$(php_unit)"
    if [ -n "$unit" ]; then
        if uses_web && uses_pretend 2; then
            systemctl enable "$unit" > /dev/null 2>&1
            systemctl restart "$unit"
        else
            disable_unit "$unit"
        fi
    fi
}

#---------------------------------------------------------------- 套用設定
check_listening()
{
    local i
    for ((i = 0; i < 10; i++)); do
        systemctl -q is-active xray && [ -n "$(ss -Hltn "sport = :$(listen_port)")" ] && return 0
        sleep 1
    done
    red "連接埠$(listen_port)未正常監聽！請查看: journalctl -u xray -n 30 ; journalctl -u nginx -n 30"
    return 1
}
# 產生並驗證設定，成功後重新啟動服務；驗證失敗時保留原設定
apply_config()
{
    local tmp backup
    tmp="$(mktemp -d)"
    xray_config > "${tmp}/config.json" || return 1
    if ! xray run -test -c "${tmp}/config.json" > "${tmp}/test.log" 2>&1; then
        cat "${tmp}/test.log"
        rm -rf "$tmp"
        red "Xray設定驗證失敗！"
        return 1
    fi
    if uses_web; then
        backup="${tmp}/backup"
        mkdir -p "$backup" "$NGINX_RUN"
        cp "${NGINX_DIR}/nginx.conf" "$SITE_CONF" "$backup" 2> /dev/null
        nginx_main_config > "${NGINX_DIR}/nginx.conf"
        site_config > "$SITE_CONF"
        if ! nginx -t -c "${NGINX_DIR}/nginx.conf"; then
            cp "$backup"/* "$NGINX_DIR" 2> /dev/null
            rm -rf "$tmp"
            red "Nginx設定驗證失敗！"
            return 1
        fi
    fi
    mkdir -p "$(dirname "$XRAY_CONFIG")"
    install -m 644 "${tmp}/config.json" "$XRAY_CONFIG"
    rm -rf "$tmp"
    systemctl stop xray
    sync_services
    if uses_web; then
        systemctl enable nginx > /dev/null 2>&1
        systemctl restart nginx || { red "Nginx啟動失敗！"; return 1; }
    else
        disable_unit nginx
    fi
    systemctl enable xray > /dev/null 2>&1
    systemctl restart xray
    check_listening
}

#---------------------------------------------------------------- 輸出連線資訊
get_server_ip()
{
    local ip url
    for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
        ip="$(curl -fsSL -4 -m 8 "$url" 2> /dev/null | tr -d ' \r\n')"
        [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && { echo "$ip"; return 0; }
    done
    for url in https://api64.ipify.org https://ipv6.icanhazip.com; do
        ip="$(curl -fsSL -6 -m 8 "$url" 2> /dev/null | tr -d ' \r\n')"
        [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" == *:* ]] && { echo "[$ip]"; return 0; }
    done
    return 1
}
urlencode()
{
    local i c out="" LC_ALL=C
    for ((i = 0; i < ${#1}; i++)); do
        c="${1:$i:1}"
        case "$c" in
            [a-zA-Z0-9._~-]) out+="$c" ;;
            *) out+="$(printf '%%%02X' "'$c")" ;;
        esac
    done
    echo -n "$out"
}
reality_links()
{
    local name names
    [ "$mode" == "reality_own" ] && names="$(all_names)" || names="$sni"
    for name in $names; do
        echo "vless://${uuid}@$1:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${name}&fp=chrome&pbk=${public_key}&sid=${short_id}&spx=%2F&type=tcp&headerType=none#Xray-REALITY"
    done
}
xhttp_links()
{
    local i name extra
    if [ "$mode" == "xhttp_split" ]; then
        extra="$(xhttp_download_settings | jq -c '{downloadSettings: .}')"
        echo "vless://${uuid}@${up_domain}:443?encryption=none&type=xhttp&security=tls&sni=${up_domain}&host=${up_domain}&path=%2F${xhttp_path#/}&mode=packet-up&alpn=h2&fp=chrome&extra=$(urlencode "$extra")#Xray-XHTTP-split"
    else
        for i in "${!domains[@]}"; do
            name="$(primary_name "$i")"
            echo "vless://${uuid}@${name}:443?encryption=none&type=xhttp&security=tls&sni=${name}&host=${name}&path=%2F${xhttp_path#/}&mode=packet-up&alpn=h2&fp=chrome#Xray-XHTTP"
        done
    fi
}
xhttp_download_settings()
{
    jq -n --arg d "$down_domain" --arg path "$xhttp_path" '{address: $d, port: 443, network: "xhttp", security: "tls",
        tlsSettings: {serverName: $d, alpn: ["h2"], fingerprint: "chrome"},
        xhttpSettings: {path: $path, host: $d}}'
}
# 上下行分離的Xray用戶端outbound
xhttp_split_client_json()
{
    jq -n --arg up "$up_domain" --arg id "$uuid" --arg path "$xhttp_path" --argjson down "$(xhttp_download_settings)" '{
        protocol: "vless",
        settings: {address: $up, port: 443, id: $id, encryption: "none"},
        streamSettings: {network: "xhttp", security: "tls",
            tlsSettings: {serverName: $up, alpn: ["h2"], fingerprint: "chrome"},
            xhttpSettings: {path: $path, host: $up, mode: "packet-up", extra: {downloadSettings: $down}}}
    }'
}
print_info()
{
    local addr links
    echo
    if [[ "$mode" == reality_* ]]; then
        addr="$(get_server_ip)" || { addr="伺服器IP"; yellow "未能取得公開IP，請將\"伺服器IP\"替換為您的伺服器IP"; }
        tyblue "------------- VLESS-TCP-XTLS-Vision-REALITY (不走CDN) -------------"
        tyblue " address    ：${addr}"
        tyblue " port       ：${port}"
        tyblue " id(UUID)   ：${uuid}"
        tyblue " flow       ：xtls-rprx-vision"
        tyblue " network    ：tcp (raw)"
        tyblue " security   ：reality"
        [ "$mode" == "reality_own" ] && tyblue " serverName ：$(all_names | tr '\n' ' ')(任選其一)" || tyblue " serverName ：${sni}"
        tyblue " fingerprint：chrome"
        tyblue " publicKey  ：${public_key}"
        tyblue " shortId    ：${short_id}"
        tyblue " spiderX    ：/        Mux：請關閉"
        links="$(reality_links "$addr")"
    else
        tyblue "------------- VLESS-XHTTP-TLS $([ "$mode" == "xhttp_split" ] && echo "(上下行分離)") -------------"
        if [ "$mode" == "xhttp_split" ]; then
            tyblue " 上行 address/host/SNI ：${up_domain}"
            tyblue " 下行 address/host/SNI ：${down_domain}"
        else
            tyblue " address/host/SNI ：$(all_names | tr '\n' ' ')(任選其一)"
        fi
        tyblue " port       ：443"
        tyblue " id(UUID)   ：${uuid}"
        tyblue " path       ：${xhttp_path}"
        tyblue " mode       ：packet-up (推薦，相容各類CDN)"
        tyblue " security   ：tls，alpn h2，fingerprint chrome，Mux 請關閉"
        tyblue " 使用CDN優選IP時，address 填優選IP，host/SNI 仍填網域"
        links="$(xhttp_links)"
    fi
    echo
    tyblue "分享連結："
    green "$links"
    echo
    if [ "$mode" == "xhttp_split" ]; then
        yellow "若用戶端匯入連結後未分離上下行，請使用以下 Xray outbound 設定："
        xhttp_split_client_json
    else
        qrencode -t ANSIUTF8 "$(head -n 1 <<< "$links")" 2> /dev/null
    fi
}

#---------------------------------------------------------------- 安裝/更新/解除安裝
# 刪除舊版腳本(原始碼編譯安裝)的內容
cleanup_legacy()
{
    legacy_installed || return 0
    yellow "偵測到舊版本腳本安裝的內容，正在移除(含網站檔案和網路硬碟資料)……"
    local unit
    for unit in nginx php-fpm cloudreve; do disable_unit "$unit"; done
    rm -rf /usr/local/nginx /usr/local/php "$CLOUDREVE_DIR" "${SYSTEMD_DIR}/nginx.service" "${SYSTEMD_DIR}/php-fpm.service" "${SYSTEMD_DIR}/cloudreve.service"
    # 舊憑證設定中的hook指向舊Nginx，需要清除
    [ -x "$ACME" ] && "$ACME" --uninstall > /dev/null 2>&1
    rm -rf "${HOME}/.acme.sh"
    systemctl daemon-reload
}
install_all()
{
    local old_domains=("${domains[@]}")
    reset_state
    read_mode
    local p ports
    if uses_web; then ports=(80 "$(listen_port)"); else ports=("$port"); fi
    install_base_packages
    for p in "${ports[@]}"; do
        ss -Hltnp "sport = :$p" | grep -Ev '"(nginx|xray)"' | grep -q . && die "TCP:${p}連接埠被其他程式佔用！請用 ss -ltnp 檢查"
    done
    uninstall_firewall
    if ask_if "是否同時升級系統套件？(y/n)"; then
        apt_get update && apt_get -y upgrade
    fi
    ask_if "是否啟用原生BBR？(y/n)" && enable_bbr

    case "$mode" in
        reality_other) read_reality_sni ;;
        xhttp_split)   read_split_domains ;;
        *)             read_domain_entry ;;
    esac
    if [[ "$mode" == reality_* ]]; then
        read_reality_security
    else
        uuid="$(new_uuid)"
        xhttp_path="/$(openssl rand -hex 5)"
    fi

    if [ -f "$STATE" ]; then
        yellow "重新安裝將清除原有的網站目錄和網路硬碟資料"
    fi
    cleanup_legacy
    remove_cloudreve
    rm -rf "$WEB_ROOT" "$SITE_CONF" "$STATE"
    # 清除不再使用的網域憑證，避免日後續期失敗
    local d
    for d in "${old_domains[@]}"; do
        printf '%s\n' "${domains[@]}" | grep -qxF "$d" || remove_cert "$d"
    done

    install_xray || die "Xray安裝失敗！"
    [[ "$mode" != reality_* ]] || generate_reality_keys || die "產生REALITY金鑰失敗！(自訂私鑰是否正確？)"
    if uses_web; then
        disable_unit nginx
        systemctl stop xray
        install_nginx
        get_certs "${!domains[@]}" || die "憑證申請失敗，請修正問題後重新執行安裝"
        local i
        for i in "${!domains[@]}"; do setup_site "$i"; done
    fi
    save_state
    apply_config || die "安裝未完成，請根據上述錯誤修正後重新安裝"
    green "-------------------安裝完成-------------------"
    local i
    for i in "${!domains[@]}"; do site_hint "$i"; done
    print_info
}
update_all()
{
    install_base_packages
    apt_get update
    if ask_if "是否升級全部系統套件？(否則只升級Nginx和php) (y/n)"; then
        apt_get -y upgrade
    else
        local pkgs
        mapfile -t pkgs < <(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' nginx 'php*' 2> /dev/null | awk '$1 == "ii" {print $2}')
        [ ${#pkgs[@]} -gt 0 ] && apt_get install -y --only-upgrade "${pkgs[@]}"
    fi
    install_xray || die "Xray更新失敗！"
    if uses_web; then
        [ -x "$ACME" ] && "$ACME" --upgrade --auto-upgrade
        uses_pretend 1 && update_cloudreve
        uses_pretend 2 && ensure_php
    fi
    apply_config && green "-------------------更新完成-------------------"
}
uninstall_all()
{
    ask_if "確定要解除安裝嗎？網站檔案、憑證和網路硬碟資料都將刪除 (y/n)" || return 0
    run_xray_install_script remove --purge || { disable_unit xray; rm -rf /usr/local/bin/xray /usr/local/etc/xray; }
    rm -rf "${SYSTEMD_DIR}/xray.service.d"
    cleanup_legacy
    disable_unit nginx
    local unit
    unit="$(php_unit)"
    [ -n "$unit" ] && disable_unit "$unit"
    remove_cloudreve
    dpkg -s nginx > /dev/null 2>&1 && apt_purge nginx
    [ -f "${STATE_DIR}/php_installed" ] && apt_purge '^php'
    rm -f /etc/apt/sources.list.d/nginx.list /etc/apt/preferences.d/99nginx /usr/share/keyrings/nginx-archive-keyring.gpg
    [ -x "$ACME" ] && "$ACME" --uninstall
    rm -rf "${HOME}/.acme.sh" "$WEB_ROOT" "$ACME_ROOT" "$NGINX_DIR" "${SYSTEMD_DIR}/nginx.service.d" "$STATE_DIR"
    systemctl daemon-reload
    green "解除安裝完成！"
}
start_all()
{
    apply_config && green "重新啟動/啟動成功！！"
}
stop_all()
{
    local unit
    unit="$(php_unit)"
    for unit in xray nginx cloudreve $unit; do
        unit_exists "$unit" && systemctl stop "$unit"
    done
    green "已停止！"
}

#---------------------------------------------------------------- 管理
# 選擇網域序號到變數 index，回傳1表示取消
select_domain()
{
    local i c
    tyblue "-----------------------$1-----------------------"
    for i in "${!domains[@]}"; do
        tyblue " $((i + 1)). $(primary_name "$i")"
    done
    yellow " 0. 取消"
    choose c "0|$(seq -s '|' 1 ${#domains[@]})"
    [ "$c" == "0" ] && return 1
    index=$((c - 1))
}
is_split_domain() { [ "$mode" == "xhttp_split" ] && { [ "${domains[$1]}" == "$up_domain" ] || [ "${domains[$1]}" == "$down_domain" ]; }; }
finish_change()
{
    apply_config || { red "修改未生效"; return 1; }
    save_state
    green "修改成功！！"
    print_info
}
add_domain()
{
    local i
    read_domain_entry
    i=$((${#domains[@]} - 1))
    get_certs "$i" || return 1
    setup_site "$i"
    finish_change && site_hint "$i"
}
delete_domain()
{
    [ ${#domains[@]} -gt 1 ] || { red "只有一個網域"; return 1; }
    local index old
    select_domain "請選擇要刪除的網域" || return 0
    is_split_domain "$index" && { red "該網域是上下行分離使用的網域，不能刪除！請先更換傳輸協定"; return 1; }
    [ "${pretends[$index]}" == "2" ] && { ask_if "該網域下的Nextcloud資料將被刪除，是否繼續？(y/n)" || return 0; }
    old="${domains[$index]}"
    unset 'domains[index]' 'www[index]' 'pretends[index]'
    domains=("${domains[@]}") www=("${www[@]}") pretends=("${pretends[@]}")
    finish_change || return 1
    remove_cert "$old"
    rm -rf "${WEB_ROOT:?}/${old}"
}
change_pretend()
{
    local index=0 allow_cloudreve=1
    if [ ${#domains[@]} -gt 1 ]; then
        select_domain "請選擇要修改偽裝類型的網域" || return 0
    fi
    local old="${pretends[$index]}"
    is_split_domain "$index" && allow_cloudreve=0
    [ "$old" != "1" ] && uses_pretend 1 && allow_cloudreve=0
    read_pretend "$allow_cloudreve"
    [ "$old" == "$pretend" ] && { yellow "偽裝類型沒有變化"; return 1; }
    [ "$old" == "2" ] && { ask_if "該網域下的Nextcloud資料將被刪除，是否繼續？(y/n)" || return 0; }
    [ "$old" == "4" ] && [ "$pretend" == "2" ] && { ask_if "該網域下的靜態網站檔案將被刪除，是否繼續？(y/n)" || return 0; }
    [ "$old" == "2" ] && rm -rf "${WEB_ROOT:?}/${domains[$index]}"
    pretends[$index]="$pretend"
    setup_site "$index"
    finish_change || return 1
    site_hint "$index"
}
reset_domains()
{
    yellow "重設網域將刪除所有現有網域(包括憑證和網站資料)"
    ask_if "是否繼續？(y/n)" || return 0
    local old=("${domains[@]}") i
    domains=() www=() pretends=()
    if [ "$mode" == "xhttp_split" ]; then read_split_domains; else read_domain_entry; fi
    get_certs "${!domains[@]}" || return 1
    uses_pretend 1 || remove_cloudreve
    for i in "${old[@]}"; do rm -rf "${WEB_ROOT:?}/${i}"; done
    for i in "${!domains[@]}"; do setup_site "$i"; done
    finish_change || return 1
    for i in "${old[@]}"; do
        printf '%s\n' "${domains[@]}" | grep -qxF "$i" || remove_cert "$i"
    done
    for i in "${!domains[@]}"; do site_hint "$i"; done
}
reinstall_cloudreve()
{
    uses_pretend 1 || { red "Cloudreve目前沒有綁定網域"; return 1; }
    ask_if "將刪除所有網路硬碟檔案和帳號資訊，確定要繼續嗎？(y/n)" || return 0
    remove_cloudreve
    update_cloudreve
    sync_services
    local i
    for i in "${!pretends[@]}"; do
        [ "${pretends[$i]}" == "1" ] && site_hint "$i"
    done
    return 0
}
change_protocol()
{
    [[ "$mode" == xhttp* ]] || { red "REALITY模式不支援更換傳輸協定，請使用\"1. 重新安裝\""; return 1; }
    local c new=()
    tyblue " 目前：$([ "$mode" == "xhttp_split" ] && echo "XHTTP上下行分離" || echo "XHTTP上下行不分離")"
    tyblue " 1. 上下行不分離"
    tyblue " 2. 上下行分離 (需要新增兩個網域作為上行/下行網域)"
    yellow " 0. 取消"
    choose c '0|1|2'
    case $c in
        0) return 0 ;;
        1)
            [ "$mode" == "xhttp" ] && { red "傳輸協定未更換"; return 1; }
            mode=xhttp up_domain="" down_domain=""
            ;;
        2)
            [ "$mode" == "xhttp_split" ] && { ask_if "原來的兩個網域會保留為普通網域。是否重新設定上行/下行網域？(y/n)" || return 0; }
            local n=${#domains[@]}
            read_split_domains
            new=("$n" "$((n + 1))")
            get_certs "${new[@]}" || return 1
            mode=xhttp_split
            for c in "${new[@]}"; do setup_site "$c"; done
            ;;
    esac
    finish_change || return 1
    for c in "${new[@]}"; do site_hint "$c"; done
}
change_id()
{
    local id
    tyblue "您現在的id是：$uuid"
    ask_if "是否要繼續？(y/n)" || return 0
    while true; do
        prompt id "請輸入新的id："
        # UUID，或不超過30位元組的自訂字串(Xray會對應為UUID)
        if [[ "$id" =~ $UUID_REGEX ]] || { [[ "$id" =~ ^[^[:space:]\"\\]+$ ]] && [ "$(echo -n "$id" | wc -c)" -le 30 ]; }; then
            break
        fi
        red "id必須是UUID，或不超過30位元組且不含空格、引號、反斜線的字串"
    done
    uuid="$id"
    finish_change
}
change_path()
{
    [[ "$mode" == xhttp* ]] || { red "沒有使用XHTTP協定！"; return 1; }
    local path
    tyblue "您現在的XHTTP path是：$xhttp_path"
    ask_if "是否要繼續？(y/n)" || return 0
    while true; do
        prompt path "請輸入新的path(/+字母數字組合)："
        [[ "$path" =~ ^/[A-Za-z0-9_.~-]+$ ]] && break
        red "path必須以/開頭，且只能包含字母、數字及_.~-"
    done
    xhttp_path="$path"
    finish_change
}

#---------------------------------------------------------------- 選單
status_of()
{
    systemctl -q is-active "$1" && echo -e "\033[32m執行中\033[36m" || echo -e "\033[31m未執行\033[36m"
}
start_menu()
{
    load_state
    tyblue "------------------------ Xray-TLS+Web 架設/管理腳本 ------------------------"
    tyblue " Xray：$(status_of xray)   Nginx：$(status_of nginx)   Cloudreve：$(status_of cloudreve)"
    if ! is_installed && legacy_installed; then
        yellow " 偵測到舊版本腳本的安裝。請選擇 1 重新安裝(原有網站和網路硬碟資料會被刪除，UUID/path會改變)"
    fi
    echo
    green  "  1. 安裝/重新安裝"
    green  "  2. 更新 (Nginx、php、Xray、Cloudreve，可選系統套件)"
    tyblue "  3. 僅更新 Xray"
    tyblue "  4. 啟用原生BBR"
    red    "  5. 解除安裝"
    tyblue "  6. 啟動/重新啟動"
    tyblue "  7. 停止"
    tyblue "  8. 查看設定資訊"
    tyblue "  9. 重設網域"
    tyblue " 10. 新增網域"
    tyblue " 11. 刪除網域"
    tyblue " 12. 修改偽裝網站類型"
    tyblue " 13. 重新安裝Cloudreve"
    tyblue " 14. 修改傳輸協定 (XHTTP分離/不分離)"
    tyblue " 15. 修改id(UUID)"
    tyblue " 16. 修改XHTTP的path"
    yellow "  0. 離開"
    local c
    choose c '[0-9]|1[0-6]'
    case $c in
        2|3|6|8|9|1[0-6]) is_installed || { red "請先安裝！(選項1)"; return 1; } ;;
    esac
    case $c in
        9|1[0-3]) uses_web || { red "REALITY(他人網域)模式沒有網域和偽裝網站，此選項不可用"; return 1; } ;;
    esac
    case $c in
        1) install_all ;;
        2) update_all ;;
        3) install_xray && apply_config && green "Xray更新完成！" ;;
        4) enable_bbr ;;
        5) uninstall_all ;;
        6) start_all ;;
        7) stop_all ;;
        8) print_info ;;
        9) reset_domains ;;
        10) add_domain ;;
        11) delete_domain ;;
        12) change_pretend ;;
        13) reinstall_cloudreve ;;
        14) change_protocol ;;
        15) change_id ;;
        16) change_path ;;
    esac
}

if [ "${BASH_SOURCE[0]}" == "$0" ]; then
    check_environment
    start_menu
fi
