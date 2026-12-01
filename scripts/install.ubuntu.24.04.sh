#!/bin/bash

# Author
# original author: https://github.com/gongzili456
# modified by: https://github.com/haoel
# fixed for Ubuntu 24.04

# Ubuntu 24.04 系统环境

COLOR_ERROR="\e[38;5;198m"
COLOR_NONE="\e[0m"
COLOR_SUCC="\e[92m"

update_core() {
    echo -e "${COLOR_ERROR}当前系统内核版本太低 <${VERSION_CURR}>，需要更新系统内核。${COLOR_NONE}"
    echo -e "${COLOR_ERROR}注意：Ubuntu 24.04 默认内核已满足要求。如果您的系统内核极低，请手动升级内核。${COLOR_NONE}"
    exit 1
}

check_bbr() {
    local curr_cc curr_qdisc
    curr_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    curr_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)

    if [ "${curr_cc}" = "bbr" ] && [ "${curr_qdisc}" = "fq" ]; then
        echo -e "${COLOR_SUCC}TCP BBR 拥塞控制算法已经启动（qdisc=${curr_qdisc}, cc=${curr_cc}）${COLOR_NONE}"
    else
        start_bbr
    fi
}

start_bbr() {
    echo "启动 TCP BBR 拥塞控制算法"
    sudo modprobe tcp_bbr 2>/dev/null || true
    echo "tcp_bbr" | sudo tee /etc/modules-load.d/bbr.conf > /dev/null
    sudo tee /etc/sysctl.d/99-bbr.conf > /dev/null <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    sudo sysctl --system > /dev/null
    sysctl net.core.default_qdisc
    sysctl net.ipv4.tcp_available_congestion_control
    sysctl net.ipv4.tcp_congestion_control
}

install_bbr() {
    # 比较版本号（修复多位数时的版本号对比问题）
    if [ "$(printf '%s\n' "${VERSION_MIN}" "${VERSION_CURR}" | sort -V | head -n1)" = "${VERSION_MIN}" ]; then
        check_bbr
    else
        update_core
    fi
}

install_docker() {
    if ! [ -x "$(command -v docker)" ]; then
        echo "开始安装 Docker CE"
        sudo apt-get update -qq
        sudo apt-get install -y ca-certificates curl
        sudo install -m 0755 -d /etc/apt/keyrings
        sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
        sudo chmod a+r /etc/apt/keyrings/docker.asc

        echo \
          "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
          $(. /etc/os-release && echo "${VERSION_CODENAME}") stable" | \
          sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

        sudo apt-get update -qq
        sudo apt-get install -y docker-ce docker-ce-cli containerd.io
        sudo systemctl enable --now docker
    else
        sudo systemctl enable --now docker >/dev/null 2>&1 || true
        echo -e "${COLOR_SUCC}Docker CE 已经安装成功了${COLOR_NONE}"
    fi
}

check_container() {
    local has_container
    # 精准匹配容器名，防止 gost 与 gost-http2 混淆
    has_container=$(sudo docker ps -a --format "{{.Names}}" | grep -Fx "$1")

    if [ -n "${has_container}" ]; then
        return 0
    else
        return 1
    fi
}

is_valid_port() {
    local port="$1"
    [[ "${port}" =~ ^[1-9][0-9]*$ ]] && [ "${port}" -ge 1 ] && [ "${port}" -le 65535 ]
}

escape_double_quoted() {
    local val="$1"
    val=${val//\\/\\\\}
    val=${val//\"/\\\"}
    printf '%s' "${val}"
}

verify_container_running() {
    local name="$1"
    local success_msg="$2"

    sleep 2
    if [ "$(sudo docker inspect -f '{{.State.Running}}' "${name}" 2>/dev/null)" = "true" ]; then
        echo -e "${COLOR_SUCC}${success_msg}${COLOR_NONE}"
        return 0
    else
        echo -e "${COLOR_ERROR}容器 ${name} 启动失败，日志如下：${COLOR_NONE}"
        sudo docker logs "${name}"
        return 1
    fi
}

install_certbot() {
    echo "开始通过 Snap 安装 certbot 命令行工具"
    sudo apt-get update -qq
    sudo apt-get install -y snapd
    sudo snap install core
    sudo snap refresh core
    sudo snap install --classic certbot

    if [ ! -e /usr/bin/certbot ]; then
        sudo ln -s /snap/bin/certbot /usr/bin/certbot
    fi
}

create_cert() {
    if ! [ -x "$(command -v certbot)" ]; then
        install_certbot
    fi

    echo "开始生成 SSL 证书"
    echo -e "${COLOR_ERROR}注意：生成证书前，需要将域名指向一个有效的 IP，且确保 80/tcp 端口未被占用。${COLOR_NONE}"
    read -r -p "是否已经将域名指向了 IP？[Y/n]: " has_record

    if [[ -n "${has_record}" ]] && ! [[ "${has_record}" = "Y" || "${has_record}" = "y" ]]; then
        echo "请操作完成后再继续。"
        return
    fi

    read -r -p "请输入你要使用的域名: " domain
    if [ -z "${domain}" ]; then
        echo -e "${COLOR_ERROR}域名不能为空！${COLOR_NONE}"
        return
    fi

    if sudo ss -tln 2>/dev/null | awk '{print $4}' | grep -Eq '(^|:)80$'; then
        echo -e "${COLOR_ERROR}检测到宿主机 80/tcp 端口已被占用，certbot --standalone 需要临时监听 80 端口，请先停止占用服务后重试。${COLOR_NONE}"
        return
    fi

    if sudo certbot certonly --standalone -d "${domain}"; then
        echo -e "${COLOR_SUCC}域名 ${domain} 的 SSL 证书申请成功。${COLOR_NONE}"
    else
        echo -e "${COLOR_ERROR}域名 ${domain} 的 SSL 证书申请失败，请检查 DNS 解析与 80/tcp 防火墙放行情况。${COLOR_NONE}"
    fi
}

install_gost_http2() {
    if ! [ -x "$(command -v docker)" ]; then
        echo -e "${COLOR_ERROR}未发现 Docker，请先安装 Docker！${COLOR_NONE}"
        return
    fi

    if check_container gost-http2; then
        echo -e "${COLOR_ERROR}Gost (HTTP2) 容器已经存在，请先手动停止并删除容器后再重新安装。${COLOR_NONE}"
        return
    fi

    echo "准备启动 Gost v3 (HTTP/2) 代理程序，将复用已有的 Let's Encrypt 证书。"
    read -r -p "请输入你要使用的域名: " DOMAIN
    read -r -p "请输入你要使用的用户名: " USER
    read -r -p "请输入你要使用的密码: " PASS
    read -r -p "请输入 HTTP/2 需要侦听的端口号（默认 443）: " PORT
    read -r -p "请输入探测伪装 knock 域名（默认 www.google.com）: " KNOCK_HOST

    if [ -z "${DOMAIN}" ] || [ -z "${USER}" ] || [ -z "${PASS}" ]; then
        echo -e "${COLOR_ERROR}域名、用户名和密码不能为空！${COLOR_NONE}"
        return
    fi

    if ! is_valid_port "${PORT}"; then
        echo -e "${COLOR_ERROR}端口未填写或不合法，使用默认端口 443！${COLOR_NONE}"
        PORT=443
    fi

    if [ -z "${KNOCK_HOST}" ]; then
        KNOCK_HOST="www.google.com"
    fi

    CERT_DIR=/etc/letsencrypt
    CERT=${CERT_DIR}/live/${DOMAIN}/fullchain.pem
    KEY=${CERT_DIR}/live/${DOMAIN}/privkey.pem

    if ! sudo test -r "${CERT}" || ! sudo test -r "${KEY}"; then
        echo -e "${COLOR_ERROR}未找到 ${DOMAIN} 的证书文件，请先创建 SSL 证书。${COLOR_NONE}"
        return
    fi

    YAML_USER=$(escape_double_quoted "${USER}")
    YAML_PASS=$(escape_double_quoted "${PASS}")
    YAML_KNOCK=$(escape_double_quoted "${KNOCK_HOST}")

    # 使用 GOST v3 YAML 配置文件，避免命令行明文暴露凭证以及特殊字符破坏 URL 解析
    sudo install -d -m 700 /etc/gost
    sudo tee /etc/gost/gost.yaml > /dev/null <<EOF
services:
  - name: gost-http2
    addr: ":${PORT}"
    handler:
      type: http2
      auth:
        username: "${YAML_USER}"
        password: "${YAML_PASS}"
      metadata:
        probeResist: "code:400"
        knock: "${YAML_KNOCK}"
    listener:
      type: http2
      tls:
        certFile: "${CERT}"
        keyFile: "${KEY}"
EOF
    sudo chmod 600 /etc/gost/gost.yaml

    echo "正在拉取最新镜像并启动 Gost v3 (HTTP/2)..."
    sudo docker pull gogost/gost:latest || true
    if ! sudo docker run -d --name gost-http2 \
        --restart=always \
        --net=host \
        -v /etc/gost/gost.yaml:/etc/gost/gost.yaml:ro \
        -v "${CERT_DIR}:${CERT_DIR}:ro" \
        gogost/gost:latest -C /etc/gost/gost.yaml; then
        echo -e "${COLOR_ERROR}Gost (HTTP2) 容器创建失败。${COLOR_NONE}"
        return
    fi

    verify_container_running gost-http2 "Gost v3 (HTTP/2) 已启动，TCP 端口为 ${PORT}。请在防火墙和云安全组放行 TCP ${PORT}。"
}

install_trojan_go() {
    if ! [ -x "$(command -v docker)" ]; then
        echo -e "${COLOR_ERROR}未发现 Docker，请先安装 Docker！${COLOR_NONE}"
        return
    fi

    if check_container trojan-go; then
        echo -e "${COLOR_ERROR}Trojan-Go 容器已经存在，请先手动停止并删除容器后再重新安装。${COLOR_NONE}"
        return
    fi

    echo "准备启动 Trojan-Go 代理程序，将复用已有的 Let's Encrypt 证书。"
    read -r -p "请输入你要使用的域名: " DOMAIN
    read -r -p "请输入你要使用的密码: " PASS
    read -r -p "请输入 Trojan 需要侦听的端口号（默认 9527）: " PORT
    read -r -p "请输入未认证流量的回落目标地址（默认 www.google.com）: " REMOTE_ADDR
    read -r -p "请输入回落目标端口（默认 80）: " REMOTE_PORT

    if [ -z "${DOMAIN}" ] || [ -z "${PASS}" ]; then
        echo -e "${COLOR_ERROR}域名和密码不能为空！${COLOR_NONE}"
        return
    fi

    if ! is_valid_port "${PORT}"; then
        echo -e "${COLOR_ERROR}端口未填写或不合法，使用默认端口 9527！${COLOR_NONE}"
        PORT=9527
    fi

    if [ -z "${REMOTE_ADDR}" ]; then
        REMOTE_ADDR="www.google.com"
    fi

    if ! is_valid_port "${REMOTE_PORT}"; then
        REMOTE_PORT=80
    fi

    CERT_DIR=/etc/letsencrypt
    CERT=${CERT_DIR}/live/${DOMAIN}/fullchain.pem
    KEY=${CERT_DIR}/live/${DOMAIN}/privkey.pem

    if ! sudo test -r "${CERT}" || ! sudo test -r "${KEY}"; then
        echo -e "${COLOR_ERROR}未找到 ${DOMAIN} 的证书文件，请先创建 SSL 证书。${COLOR_NONE}"
        return
    fi

    JSON_PASS=$(escape_double_quoted "${PASS}")
    JSON_DOMAIN=$(escape_double_quoted "${DOMAIN}")
    JSON_REMOTE_ADDR=$(escape_double_quoted "${REMOTE_ADDR}")

    sudo install -d -m 700 /etc/trojan-go
    sudo tee /etc/trojan-go/config.json > /dev/null <<EOF
{
    "run_type": "server",
    "local_addr": "0.0.0.0",
    "local_port": ${PORT},
    "remote_addr": "${JSON_REMOTE_ADDR}",
    "remote_port": ${REMOTE_PORT},
    "password": [
        "${JSON_PASS}"
    ],
    "ssl": {
        "cert": "${CERT}",
        "key": "${KEY}",
        "sni": "${JSON_DOMAIN}"
    },
    "router": {
        "enabled": true,
        "block": [
            "geoip:private"
        ],
        "geoip": "/usr/share/trojan-go/geoip.dat",
        "geosite": "/usr/share/trojan-go/geosite.dat"
    }
}
EOF
    sudo chmod 600 /etc/trojan-go/config.json

    echo "正在拉取最新镜像并启动 Trojan-Go..."
    sudo docker pull teddysun/trojan-go:latest || true
    if ! sudo docker run -d --name trojan-go \
        --restart=always \
        --net=host \
        -v /etc/trojan-go/config.json:/etc/trojan-go/config.json:ro \
        -v "${CERT_DIR}:${CERT_DIR}:ro" \
        teddysun/trojan-go:latest; then
        echo -e "${COLOR_ERROR}Trojan-Go 容器创建失败。${COLOR_NONE}"
        return
    fi

    verify_container_running trojan-go "Trojan-Go 已启动，TCP 端口为 ${PORT}（已启用 geoip:private 内网防护）。请在防火墙和云安全组放行 TCP ${PORT}。"
}

tune_hysteria2_udp_buffer() {
    echo "配置 Hysteria2 推荐的内核 UDP 缓冲区（16 MB）..."
    sudo tee /etc/sysctl.d/99-hysteria2.conf > /dev/null <<'EOF'
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
    sudo sysctl --system > /dev/null
}

setup_hysteria2_port_hopping() {
    local target_port="${1:-}"
    local default_port="443"
    local default_iface hop_range hop_start hop_end iface service_file

    if [ -z "${target_port}" ] && sudo test -r /etc/hysteria2/config.yaml; then
        default_port=$(sudo awk -F':' '/^listen:/ {gsub(/[[:space:]"\047]/, "", $NF); print $NF; exit}' /etc/hysteria2/config.yaml)
        if ! is_valid_port "${default_port}"; then
            default_port="443"
        fi
    fi

    if [ -z "${target_port}" ]; then
        read -r -p "请输入 Hysteria2 实际监听的 UDP 端口（默认 ${default_port}）: " target_port
        if [ -z "${target_port}" ]; then
            target_port="${default_port}"
        fi
    fi

    if ! is_valid_port "${target_port}"; then
        echo -e "${COLOR_ERROR}监听端口 ${target_port} 不合法，已取消端口跳跃配置。${COLOR_NONE}"
        return 1
    fi

    read -r -p "请输入 UDP 端口跳跃范围（默认 20000-50000）: " hop_range
    if [ -z "${hop_range}" ]; then
        hop_range="20000-50000"
    fi

    if ! [[ "${hop_range}" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        echo -e "${COLOR_ERROR}端口范围格式错误，应为 起始端口-结束端口（例如 20000-50000）。${COLOR_NONE}"
        return 1
    fi

    hop_start="${BASH_REMATCH[1]}"
    hop_end="${BASH_REMATCH[2]}"

    if ! is_valid_port "${hop_start}" || ! is_valid_port "${hop_end}" || [ "${hop_start}" -ge "${hop_end}" ]; then
        echo -e "${COLOR_ERROR}端口范围 ${hop_range} 不合法（需满足 1 <= 起始端口 < 结束端口 <= 65535）。${COLOR_NONE}"
        return 1
    fi

    if [ "${target_port}" -ge "${hop_start}" ] && [ "${target_port}" -le "${hop_end}" ]; then
        echo -e "${COLOR_ERROR}监听端口 ${target_port} 不应在跳跃范围 ${hop_range} 内，请重新规划端口范围。${COLOR_NONE}"
        return 1
    fi

    default_iface=$(ip -4 route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')
    read -r -p "请输入外网网卡名称（自动检测为 ${default_iface:-eth0}，回车采用默认值）: " iface
    if [ -z "${iface}" ]; then
        iface="${default_iface:-eth0}"
    fi

    if ! ip link show "${iface}" >/dev/null 2>&1; then
        echo -e "${COLOR_ERROR}未找到网卡 ${iface}，请使用 ip -br addr 确认网卡名后重试。${COLOR_NONE}"
        return 1
    fi

    if ! [ -x "$(command -v iptables)" ]; then
        echo "未检测到 iptables，正在安装..."
        sudo apt-get update -qq
        sudo apt-get install -y iptables
    fi

    service_file="/etc/systemd/system/hysteria2-port-hopping.service"

    # 若之前已存在旧服务，先停止以清理旧的 NAT 转发规则
    if sudo systemctl is-active --quiet hysteria2-port-hopping.service 2>/dev/null; then
        sudo systemctl stop hysteria2-port-hopping.service
    fi

    sudo tee "${service_file}" > /dev/null <<EOF
[Unit]
Description=Hysteria2 UDP Port Hopping NAT Rule (${hop_start}-${hop_end} -> ${target_port})
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'iptables -t nat -C PREROUTING -i ${iface} -p udp --dport ${hop_start}:${hop_end} -j REDIRECT --to-ports ${target_port} 2>/dev/null || iptables -t nat -A PREROUTING -i ${iface} -p udp --dport ${hop_start}:${hop_end} -j REDIRECT --to-ports ${target_port}'
ExecStop=/bin/sh -c 'iptables -t nat -D PREROUTING -i ${iface} -p udp --dport ${hop_start}:${hop_end} -j REDIRECT --to-ports ${target_port} 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF

    sudo systemctl daemon-reload
    if ! sudo systemctl enable --now hysteria2-port-hopping.service; then
        echo -e "${COLOR_ERROR}端口跳跃服务启动失败，请执行 sudo systemctl status hysteria2-port-hopping.service 排查。${COLOR_NONE}"
        return 1
    fi

    echo -e "${COLOR_SUCC}Hysteria2 端口跳跃已生效并配置开机持久化：${iface} UDP ${hop_start}-${hop_end} -> ${target_port}${COLOR_NONE}"
    echo -e "${COLOR_SUCC}请确保云安全组 / 防火墙已放行 UDP ${target_port} 以及 UDP ${hop_start}-${hop_end}。${COLOR_NONE}"
    HOP_RANGE_APPLIED="${hop_start}-${hop_end}"
}

install_hysteria2() {
    if ! [ -x "$(command -v docker)" ]; then
        echo -e "${COLOR_ERROR}未发现 Docker，请先安装 Docker！${COLOR_NONE}"
        return
    fi

    if check_container tobyxdd-hysteria2; then
        echo -e "${COLOR_ERROR}Hysteria2 容器已经存在，请先删除容器后再重新安装。${COLOR_NONE}"
        return
    fi

    echo "Hysteria2 将复用已有的 Let's Encrypt 证书。"
    read -r -p "请输入证书对应的域名: " DOMAIN
    read -r -p "请输入 Hysteria2 认证密码: " PASS
    read -r -p "请输入 Hysteria2 混淆密码（Salamander，留空则不启用混淆）: " OBFS_PASS
    read -r -p "请输入 Hysteria2 UDP 监听端口（默认 443）: " PORT
    read -r -p "请输入伪装反代站点 URL（如 https://news.ycombinator.com/，留空则跳过）: " MASQ_URL

    if [ -z "${DOMAIN}" ] || [ -z "${PASS}" ]; then
        echo -e "${COLOR_ERROR}域名和认证密码不能为空！${COLOR_NONE}"
        return
    fi

    if ! is_valid_port "${PORT}"; then
        echo -e "${COLOR_ERROR}端口未填写或不合法，使用默认 UDP 端口 443！${COLOR_NONE}"
        PORT=443
    fi

    CERT_DIR=/etc/letsencrypt
    CERT=${CERT_DIR}/live/${DOMAIN}/fullchain.pem
    KEY=${CERT_DIR}/live/${DOMAIN}/privkey.pem

    if ! sudo test -r "${CERT}" || ! sudo test -r "${KEY}"; then
        echo -e "${COLOR_ERROR}未找到 ${DOMAIN} 的证书文件，请先创建 SSL 证书。${COLOR_NONE}"
        return
    fi

    YAML_PASS=$(escape_double_quoted "${PASS}")

    sudo install -d -m 700 /etc/hysteria2
    sudo tee /etc/hysteria2/config.yaml > /dev/null <<EOF
listen: :${PORT}
tls:
  cert: ${CERT}
  key: ${KEY}
auth:
  type: password
  password: "${YAML_PASS}"
EOF

    if [ -n "${OBFS_PASS}" ]; then
        YAML_OBFS_PASS=$(escape_double_quoted "${OBFS_PASS}")
        sudo tee -a /etc/hysteria2/config.yaml > /dev/null <<EOF
obfs:
  type: salamander
  salamander:
    password: "${YAML_OBFS_PASS}"
EOF
    fi

    if [ -n "${MASQ_URL}" ]; then
        YAML_MASQ_URL=$(escape_double_quoted "${MASQ_URL}")
        sudo tee -a /etc/hysteria2/config.yaml > /dev/null <<EOF
masquerade:
  type: proxy
  proxy:
    url: "${YAML_MASQ_URL}"
    rewriteHost: true
EOF
    fi

    sudo chmod 600 /etc/hysteria2/config.yaml

    tune_hysteria2_udp_buffer

    echo "正在拉取最新镜像并启动 Hysteria2..."
    sudo docker pull tobyxdd/hysteria:latest || true
    if ! sudo docker run -d --name tobyxdd-hysteria2 \
        --restart=always \
        --net=host \
        -v /etc/hysteria2/config.yaml:/etc/hysteria/config.yaml:ro \
        -v "${CERT_DIR}:${CERT_DIR}:ro" \
        tobyxdd/hysteria:latest server -c /etc/hysteria/config.yaml; then
        echo -e "${COLOR_ERROR}Hysteria2 容器创建失败。${COLOR_NONE}"
        return
    fi

    if verify_container_running tobyxdd-hysteria2 "Hysteria2 已启动，主 UDP 端口为 ${PORT}。"; then
        HOP_RANGE_APPLIED=""
        read -r -p "是否启用 UDP 端口跳跃（Port Hopping，推荐，客户端对应 ports 字段）？[Y/n]: " enable_hop
        if [ -z "${enable_hop}" ] || [[ "${enable_hop}" = "Y" || "${enable_hop}" = "y" ]]; then
            setup_hysteria2_port_hopping "${PORT}"
        fi

        echo ""
        echo -e "${COLOR_SUCC}====== Hysteria2 客户端配置参考 ======${COLOR_NONE}"
        echo "server: ${DOMAIN}"
        echo "port: ${PORT}"
        if [ -n "${HOP_RANGE_APPLIED}" ]; then
            echo "ports: ${HOP_RANGE_APPLIED}"
        fi
        if [ -n "${OBFS_PASS}" ]; then
            echo "obfs: salamander（已启用）"
        else
            echo "obfs: 未启用"
        fi
        echo -e "${COLOR_SUCC}======================================${COLOR_NONE}"
    fi
}

crontab_exists() {
    sudo crontab -l 2>/dev/null | grep -F "$1" >/dev/null 2>&1
}

create_cron_job() {
    local hook_dir="/etc/letsencrypt/renewal-hooks/deploy"
    local hook_file="${hook_dir}/restart-proxy-containers.sh"

    # 使用 Certbot deploy hook：仅在证书真正续签成功时，重启实际运行中的代理容器
    sudo install -d -m 755 "${hook_dir}"
    sudo tee "${hook_file}" > /dev/null <<'EOF'
#!/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
for name in gost-http2 trojan-go tobyxdd-hysteria2; do
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq "${name}"; then
        docker restart "${name}" >/dev/null 2>&1 || true
    fi
done
EOF
    sudo chmod 755 "${hook_file}"
    echo -e "${COLOR_SUCC}已安装证书续签 deploy hook：${hook_file}${COLOR_NONE}"

    # 清理旧版本写入的 --force-renewal 危险任务（如存在）
    if crontab_exists "certbot renew --force-renewal"; then
        echo "检测到旧版 --force-renewal 定时任务，正在清理以避免触发 Let's Encrypt 速率限制..."
        local filtered_cron
        filtered_cron=$(sudo crontab -l 2>/dev/null \
            | grep -Fv "certbot renew --force-renewal" \
            | grep -Fv "docker restart gost-http2 trojan-go tobyxdd-hysteria2" || true)
        if [ -n "${filtered_cron}" ]; then
            printf '%s\n' "${filtered_cron}" | sudo crontab -
        else
            sudo crontab -r 2>/dev/null || true
        fi
    fi

    # Snap 版 certbot 自带 systemd timer；仅在未启用该 timer 时添加常规 renew cron
    if sudo systemctl is-enabled --quiet snap.certbot.renew.timer 2>/dev/null; then
        echo -e "${COLOR_SUCC}系统已启用 snap.certbot.renew.timer，续签成功后将自动触发容器重启，无需重复添加 crontab。${COLOR_NONE}"
    else
        if ! crontab_exists "/usr/bin/certbot renew -q"; then
            (sudo crontab -l 2>/dev/null; echo "15 3 * * * /usr/bin/certbot renew -q") | sudo crontab -
            echo -e "${COLOR_SUCC}成功安装证书自动续签定时作业（无 --force-renewal）！${COLOR_NONE}"
        else
            echo -e "${COLOR_SUCC}证书自动续签定时作业已经安装过！${COLOR_NONE}"
        fi
    fi
}

install_shadowsocks() {
    if ! [ -x "$(command -v docker)" ]; then
        echo -e "${COLOR_ERROR}未发现 Docker，请先安装 Docker！${COLOR_NONE}"
        return
    fi

    if check_container ss; then
        echo -e "${COLOR_ERROR}ShadowSocks 容器已经存在，请先手动停止并删除容器后再重新安装。${COLOR_NONE}"
        return
    fi

    echo "准备启动 Shadowsocks (shadowsocks-rust) 代理程序，默认使用现代 AEAD 加密（aes-256-gcm）。"
    read -r -p "请输入你要使用的密码: " PASS
    read -r -p "请输入 Shadowsocks 需要侦听的端口号（默认 1984）: " PORT
    read -r -p "请输入加密方式（1: aes-256-gcm [默认], 2: chacha20-ietf-poly1305）: " METHOD_OPT

    if [ -z "${PASS}" ]; then
        echo -e "${COLOR_ERROR}密码不能为空！${COLOR_NONE}"
        return
    fi

    if ! is_valid_port "${PORT}"; then
        echo -e "${COLOR_ERROR}端口未填写或不合法，使用默认端口 1984！${COLOR_NONE}"
        PORT=1984
    fi

    case "${METHOD_OPT}" in
        2)
            METHOD="chacha20-ietf-poly1305"
            ;;
        ""|1)
            METHOD="aes-256-gcm"
            ;;
        *)
            echo -e "${COLOR_ERROR}未识别选项，使用默认加密方式 aes-256-gcm。${COLOR_NONE}"
            METHOD="aes-256-gcm"
            ;;
    esac

    JSON_PASS=$(escape_double_quoted "${PASS}")

    # ssserver-rust 启动时先以 root 读取配置文件，再降权至 nobody，600 权限可安全读取
    sudo install -d -m 700 /etc/shadowsocks-rust
    sudo tee /etc/shadowsocks-rust/config.json > /dev/null <<EOF
{
    "server": "0.0.0.0",
    "server_port": ${PORT},
    "password": "${JSON_PASS}",
    "method": "${METHOD}",
    "timeout": 300,
    "mode": "tcp_and_udp"
}
EOF
    sudo chmod 600 /etc/shadowsocks-rust/config.json

    echo "正在拉取最新镜像并启动 Shadowsocks (shadowsocks-rust)..."
    sudo docker pull ghcr.io/shadowsocks/ssserver-rust:latest || true
    if ! sudo docker run -d --name ss \
        --restart=always \
        -p "${PORT}:${PORT}/tcp" \
        -p "${PORT}:${PORT}/udp" \
        -v /etc/shadowsocks-rust/config.json:/etc/shadowsocks-rust/config.json:ro \
        ghcr.io/shadowsocks/ssserver-rust:latest; then
        echo -e "${COLOR_ERROR}ShadowSocks 容器创建失败。${COLOR_NONE}"
        return
    fi

    verify_container_running ss "Shadowsocks (shadowsocks-rust) 已启动，端口为 ${PORT}（TCP+UDP），加密方式为 ${METHOD}。请在防火墙和云安全组放行 TCP/UDP ${PORT}。"
}

install_vpn() {
    if ! [ -x "$(command -v docker)" ]; then
        echo -e "${COLOR_ERROR}未发现 Docker，请先安装 Docker！${COLOR_NONE}"
        return
    fi

    if check_container vpn; then
        echo -e "${COLOR_ERROR}VPN 容器已经存在，请先手动停止并删除容器后再重新安装。${COLOR_NONE}"
        return
    fi

    echo "准备启动 SoftEther VPN (L2TP/IPSec + OpenVPN) 服务，为了安全，所有凭证均不能为空。"
    read -r -p "请输入你要使用的用户名: " USER
    read -r -p "请输入你要使用的密码: " PASS
    read -r -p "请输入你要使用的 PSK Key: " PSK

    if [ -z "${USER}" ] || [ -z "${PASS}" ] || [ -z "${PSK}" ]; then
        echo -e "${COLOR_ERROR}用户名、密码和 PSK Key 均不能为空（避免回退到不安全的默认凭证）！${COLOR_NONE}"
        return
    fi

    echo "正在拉取最新镜像并启动 SoftEther VPN..."
    sudo docker pull siomiz/softethervpn:latest || true
    # 按官方 README 仅授予 NET_ADMIN 权限，替代高危的 --privileged
    if ! sudo docker run -d --name vpn \
        --cap-add NET_ADMIN \
        --restart=always \
        -e PSK="${PSK}" \
        -e USERNAME="${USER}" \
        -e PASSWORD="${PASS}" \
        -p 500:500/udp \
        -p 4500:4500/udp \
        -p 1701:1701/tcp \
        -p 1194:1194/udp \
        siomiz/softethervpn:latest; then
        echo -e "${COLOR_ERROR}VPN 容器创建失败。${COLOR_NONE}"
        return
    fi

    verify_container_running vpn "SoftEther VPN 已启动。请在防火墙和云安全组放行 UDP 500、UDP 4500、TCP 1701、UDP 1194。"
}

install_brook() {
    echo -e "${COLOR_ERROR}Brook 原第三方安装脚本已失效，建议直接下载官方 release 版本或使用 Docker 安装。${COLOR_NONE}"
    echo "如需继续，请手动查阅官方项目：https://github.com/txthinking/brook"
}

init() {
    VERSION_CURR=$(uname -r | awk -F '-' '{print $1}')
    VERSION_MIN="4.9.0"

    COLUMNS=50
    echo -e "\n菜单选项\n"

    while true; do
        PS3="Please select an option: "
        re='^[0-9]+$'
        select opt in "安装 TCP BBR 拥塞控制算法" \
                    "安装 Docker 服务程序" \
                    "创建 SSL 证书" \
                    "安装 Hysteria2 代理服务" \
                    "配置/修复 Hysteria2 端口跳跃（持久化）" \
                    "安装 Trojan-Go 服务" \
                    "安装 Gost HTTP/2 代理服务" \
                    "安装 ShadowSocks 代理服务" \
                    "安装 VPN/L2TP 服务" \
                    "安装 Brook 代理服务" \
                    "配置证书自动续签 Hook / CronJob" \
                    "退出"; do

            if ! [[ "${REPLY}" =~ ${re} ]]; then
                echo -e "${COLOR_ERROR}Invalid option. Please input a number.${COLOR_NONE}"
                break
            elif (( REPLY == 1 )); then
                install_bbr
                break
            elif (( REPLY == 2 )); then
                install_docker
                break
            elif (( REPLY == 3 )); then
                create_cert
                break
            elif (( REPLY == 4 )); then
                install_hysteria2
                break
            elif (( REPLY == 5 )); then
                setup_hysteria2_port_hopping
                break
            elif (( REPLY == 6 )); then
                install_trojan_go
                break
            elif (( REPLY == 7 )); then
                install_gost_http2
                break
            elif (( REPLY == 8 )); then
                install_shadowsocks
                break
            elif (( REPLY == 9 )); then
                install_vpn
                break
            elif (( REPLY == 10 )); then
                install_brook
                break
            elif (( REPLY == 11 )); then
                create_cron_job
                break
            elif (( REPLY == 12 )); then
                exit 0
            else
                echo -e "${COLOR_ERROR}Invalid option. Try another one.${COLOR_NONE}"
            fi
        done
    done
}

init
