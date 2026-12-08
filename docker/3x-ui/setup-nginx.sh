#!/bin/bash

# 3x-ui + Nginx 自动安装脚本（SNI 分流版）
# 对应本目录 docker-compose.yml（3xui + nginx 双容器）与 nginx/ 配置：
#   - 3x-ui 不发布端口，nginx 发布 80/443/8443
#   - 443 端口在 stream 层按 SNI 分流：伪装域名透传给 Xray，其余走 nginx 自身 HTTPS(8443)
#   - 80/8443 按路径反代面板(/3xui)与订阅(/3xuisub/、/3xclash/)
#
# 用法：
#   sudo bash setup-nginx.sh                            # 默认域名安装
#   sudo bash setup-nginx.sh -d panel.example.com -s sni.example.com
#   bash setup-nginx.sh -g                              # 只生成配置文件，不安装/启动（无需 root）
#   sudo bash setup-nginx.sh -f                         # 强制重新生成配置（旧文件自动备份）
#
# 说明：
#   - 可单独复制本脚本到新服务器运行（自动生成 compose 与 nginx 配置），
#     也可在同步目录中运行：已有配置、数据库、证书不会被覆盖。
#   - 网站证书放在 nginx/certs/<域名>.pem / .key；缺失时先生成自签名证书保证能启动。
#   - 代理入站的 TLS 证书在 3x-ui 面板中配置（nginx 只透传、不解密）。

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# 默认域名（可用参数覆盖）
WEB_DOMAIN="us.chenlaoshi.pw"   # 网站/面板/订阅域名（8443 HTTPS）
SNI_DOMAIN="docs.qq.com"        # 443 分流伪装域名（透传给 Xray）

# nginx 对外发布的端口
WEB_PORTS=(80 443 8443)

FORCE=0        # -f：强制重新生成配置
GEN_ONLY=0     # -g：只生成配置，不安装/启动
FRESH_DB=0     # 是否全新数据库（决定安装后是否提示面板初始化设置）
SELF_SIGNED=0  # 是否生成了自签名证书
PKG_MGR=""     # apt | dnf | yum
TS=$(date +%Y%m%d-%H%M%S)

# 脚本所在目录（所有相对路径都基于它，脚本可在任意位置被调用）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 打印带颜色的信息
info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

usage() {
    cat << 'USAGE'
用法: bash setup-nginx.sh [选项]

选项:
  -d, --domain <域名>    网站/面板/订阅域名（默认: us.chenlaoshi.pw）
                         证书路径: nginx/certs/<域名>.pem / .key
  -s, --sni <域名>       443 SNI 分流伪装域名（默认: docs.qq.com）
  -f, --force            强制重新生成 compose/nginx 配置（旧文件备份为 *.bak-时间戳）
  -g, --gen-only         只生成配置文件，不安装 Docker/不启动服务（无需 root）
  -h, --help             显示本帮助

示例:
  sudo bash setup-nginx.sh -d panel.example.com -s sni.example.com
  bash setup-nginx.sh -g -d panel.example.com
USAGE
}

# 解析参数
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -d|--domain)
                [ $# -ge 2 ] || { error "$1 缺少参数值"; exit 1; }
                WEB_DOMAIN="$2"; shift 2 ;;
            -s|--sni)
                [ $# -ge 2 ] || { error "$1 缺少参数值"; exit 1; }
                SNI_DOMAIN="$2"; shift 2 ;;
            -f|--force)
                FORCE=1; shift ;;
            -g|--gen-only)
                GEN_ONLY=1; shift ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                error "未知参数: $1"; usage; exit 1 ;;
        esac
    done

    # 简单校验域名，避免非法字符进入 nginx 配置 / sed 替换
    if [[ ! "$WEB_DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
        error "非法网站域名: $WEB_DOMAIN"; exit 1
    fi
    if [[ ! "$SNI_DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
        error "非法 SNI 域名: $SNI_DOMAIN"; exit 1
    fi
}

# 检查是否为 root 用户
check_root() {
    if [ "$EUID" -ne 0 ]; then
        error "请使用 root 用户运行此脚本，或使用 sudo（只生成配置可用 -g）"
        exit 1
    fi
}

# 识别发行版并选择包管理器
detect_os() {
    if [ ! -f /etc/os-release ]; then
        error "无法识别操作系统（缺少 /etc/os-release）"
        exit 1
    fi

    # shellcheck disable=SC1091
    . /etc/os-release
    info "检测到系统: ${PRETTY_NAME:-$ID}"

    case "$ID" in
        debian|ubuntu)
            PKG_MGR="apt"
            ;;
        centos|rhel|rocky|almalinux|fedora|ol|amzn)
            if command -v dnf &> /dev/null; then
                PKG_MGR="dnf"
            elif command -v yum &> /dev/null; then
                PKG_MGR="yum"
            else
                error "未找到 dnf 或 yum 包管理器"
                exit 1
            fi
            ;;
        *)
            # 依据 ID_LIKE 兜底判断
            case "$ID_LIKE" in
                *debian*)
                    PKG_MGR="apt"
                    ;;
                *rhel*|*fedora*)
                    if command -v dnf &> /dev/null; then PKG_MGR="dnf"; else PKG_MGR="yum"; fi
                    ;;
                *)
                    error "不支持的发行版: $ID"
                    exit 1
                    ;;
            esac
            ;;
    esac

    info "包管理器: $PKG_MGR"
}

# 确保 curl 已安装（最小化安装的系统可能没有）
ensure_prerequisites() {
    if command -v curl &> /dev/null; then
        return 0
    fi

    info "正在安装 curl..."
    if [ "$PKG_MGR" = "apt" ]; then
        apt-get update -y
        DEBIAN_FRONTEND=noninteractive apt-get install -y curl
    else
        $PKG_MGR install -y curl
    fi
}

# 安装 Docker
install_docker() {
    info "正在安装 Docker..."

    if command -v docker &> /dev/null; then
        info "Docker 已经安装，跳过安装步骤"
        return 0
    fi

    # 官方脚本会自动识别 Debian/Ubuntu 与 RHEL 系发行版
    curl -fsSL https://get.docker.com -o get-docker.sh
    sh get-docker.sh
    rm -f get-docker.sh

    info "Docker 安装完成"
}

# 检查 Docker 安装
check_docker() {
    info "正在检查 Docker 安装..."

    if ! command -v docker &> /dev/null; then
        error "Docker 安装失败！"
        exit 1
    fi
    info "Docker 安装成功: $(docker --version)"

    if docker compose version &> /dev/null; then
        info "Docker Compose 安装成功: $(docker compose version)"
    else
        error "Docker Compose 未安装或不可用！"
        exit 1
    fi

    systemctl start docker
    systemctl enable docker

    info "Docker 服务已启动并设置为开机自启"
}

# 判断 SELinux 是否为 Enforcing（RHEL 系默认开启）
selinux_enforcing() {
    command -v getenforce &> /dev/null && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]
}

# 放行防火墙端口（80/443/8443）
configure_firewall() {
    # RHEL 系：firewalld
    if command -v firewall-cmd &> /dev/null && systemctl is-active --quiet firewalld; then
        info "检测到 firewalld 正在运行，放行 TCP 端口: ${WEB_PORTS[*]}"
        local port_args=()
        for p in "${WEB_PORTS[@]}"; do
            port_args+=(--add-port="$p/tcp")
        done
        firewall-cmd --permanent "${port_args[@]}"
        firewall-cmd --reload
        info "firewalld 端口放行完成"
        return 0
    fi

    # Debian 系：ufw
    if command -v ufw &> /dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        info "检测到 ufw 正在运行，放行 TCP 端口: ${WEB_PORTS[*]}"
        for p in "${WEB_PORTS[@]}"; do
            ufw allow "$p/tcp"
        done
        info "ufw 端口放行完成"
        return 0
    fi

    info "未检测到运行中的 firewalld/ufw，跳过本机防火墙配置"
    warn "若服务器有云厂商安全组，请记得在控制台放行 TCP 端口: ${WEB_PORTS[*]}"
}

# 备份文件（覆盖生成前调用，绝不备份/覆盖数据库与证书）
backup_file() {
    if [ -f "$1" ]; then
        cp -a "$1" "$1.bak-$TS"
        info "已备份: $1 -> $1.bak-$TS"
    fi
}

# 创建目录结构（compose 挂载所需）
prepare_dirs() {
    mkdir -p db nginx/conf.d nginx/html nginx/certs nginx/logs
    info "目录结构就绪: db/ nginx/{conf.d,html,certs,logs}"
}

# 生成 docker-compose.yml（3xui + nginx，与仓库版本一致，数据目录为 ./db/）
generate_compose() {
    if [ -f docker-compose.yml ] && [ "$FORCE" -eq 0 ]; then
        info "docker-compose.yml 已存在，保留现有文件"
        return 0
    fi

    backup_file docker-compose.yml

    # SELinux Enforcing 时，bind mount 必须加 :Z 标签，否则容器内无读写权限
    VOLUME_TAG=""
    if selinux_enforcing; then
        VOLUME_TAG=":Z"
        warn "检测到 SELinux 为 Enforcing，数据卷将自动添加 :Z 标签"
    fi

    cat > docker-compose.yml << EOF
version: '3.8'
services:
  3xui:
    image: ghcr.io/mhsanaei/3x-ui:latest
    container_name: 3xui_app
    # hostname: yourhostname <- optional
    #ports:
     # - "443:443"
      #- "2096:2096"
      #- "2053:2053"
    expose:
      - "443"
      - "2053"
      - "2096"
    volumes:
      # 3x-ui 数据库与配置
      - ./db/:/etc/x-ui/${VOLUME_TAG}
    environment:
      - TZ=Asia/Shanghai
      - XRAY_VMESS_AEAD_FORCED="false"
      - XUI_ENABLE_FAIL2BAN="true"
    #tty: true
    #network_mode: host
    restart: unless-stopped
    networks:
      - proxy
  nginx:
    image: nginx:alpine
    container_name: nginx
    restart: unless-stopped

    ports:
      - "80:80"
      - "443:443"
      - "8443:8443"

    volumes:
      # Nginx 配置
      - ./nginx/nginx.conf:/etc/nginx/nginx.conf:ro${VOLUME_TAG}

      # 网站配置
      - ./nginx/conf.d:/etc/nginx/conf.d:ro${VOLUME_TAG}

      # 网站文件
      - ./nginx/html:/usr/share/nginx/html:ro${VOLUME_TAG}

      # HTTPS 证书
      - ./nginx/certs:/etc/nginx/certs:ro${VOLUME_TAG}

      # 日志
      - ./nginx/logs:/var/log/nginx${VOLUME_TAG}
    depends_on:
      - 3xui
    networks:
      - proxy

networks:
  proxy:
    driver: bridge
EOF

    info "docker-compose.yml 生成完成（3xui + nginx）"
}

# 兼容旧版 compose 的 ./3x-ui/db/ 挂载路径（单容器脚本遗留）：
# 若现有数据库在 ./db/ 而 compose 却挂载 ./3x-ui/db/，自动修正（先备份）
fix_db_mount() {
    if grep -q '\./3x-ui/db/' docker-compose.yml; then
        if [ -f db/x-ui.db ] && [ ! -f 3x-ui/db/x-ui.db ]; then
            backup_file docker-compose.yml
            sed -i 's|\./3x-ui/db/|./db/|g' docker-compose.yml
            warn "compose 原挂载 ./3x-ui/db/，但现有数据库在 ./db/，已修正为 ./db/（原文件已备份）"
        else
            mkdir -p 3x-ui/db
            info "compose 使用 ./3x-ui/db/ 数据目录，已确保存在"
        fi
    fi
}

# 生成 nginx 主配置（stream SNI 分流 + http）
generate_nginx_conf() {
    if [ -f nginx/nginx.conf ] && [ "$FORCE" -eq 0 ]; then
        info "nginx/nginx.conf 已存在，保留现有文件"
        return 0
    fi

    backup_file nginx/nginx.conf

    # 使用引号 heredoc + 占位符替换，避免 nginx 变量被 shell 展开
    cat > nginx/nginx.conf << 'NGINXEOF'
user nginx;

worker_processes auto;

events {
    worker_connections 1024;
}

stream {
    map $ssl_preread_server_name $backend {
        __SNI_DOMAIN__    xray_backend;

        # www.example.com   web_backend;
        # panel.example.com web_backend;

        # default           reject_backend;
        default             web_backend;
    }

    upstream xray_backend {
        server 3xui:443;
    }

    # 转发给同一个 Nginx 容器的 HTTPS 监听端口
    upstream web_backend {
        server 127.0.0.1:8443;
    }

    upstream reject_backend {
        server 127.0.0.1:9;
    }

    server {
        listen 443;
        ssl_preread on;
        proxy_pass $backend;

        proxy_connect_timeout 5s;
        proxy_timeout 1h;
    }
}

http {
    include       /etc/nginx/mime.types;
    default_type  application/octet-stream;

    sendfile on;
    keepalive_timeout 65;

    access_log /var/log/nginx/access.log;
    error_log  /var/log/nginx/error.log warn;

    include /etc/nginx/conf.d/*.conf;
}
NGINXEOF

    sed -i "s|__SNI_DOMAIN__|${SNI_DOMAIN}|g" nginx/nginx.conf
    info "nginx/nginx.conf 生成完成（SNI 分流域名: ${SNI_DOMAIN}）"
}

# 生成站点配置 nginx/conf.d/default.conf
# 优先复用仓库中的 nginx/default.conf（README：需放入 conf.d/ 才会被加载）
generate_site_conf() {
    if [ -f nginx/conf.d/default.conf ] && [ "$FORCE" -eq 0 ]; then
        info "nginx/conf.d/default.conf 已存在，保留现有文件"
        return 0
    fi

    if [ -f nginx/default.conf ] && [ "$FORCE" -eq 0 ]; then
        cp nginx/default.conf nginx/conf.d/default.conf
        info "已复制 nginx/default.conf -> nginx/conf.d/default.conf"
        return 0
    fi

    backup_file nginx/conf.d/default.conf

    cat > nginx/conf.d/default.conf << 'SITEEOF'
# HTTP：同样反代面板与订阅路径
server {
    listen 80;
    server_name _;

    root /usr/share/nginx/html;
    index index.html;

    location /3xui {
        proxy_pass http://3xui_app:2053;

        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location ^~ /3xuisub/ {
        proxy_http_version 1.1;

        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Host $http_host;
        proxy_set_header X-Forwarded-Port $server_port;
        proxy_set_header X-Forwarded-Proto $scheme;

        proxy_set_header Range $http_range;
        proxy_set_header If-Range $http_if_range;

        proxy_redirect off;

        proxy_pass http://3xui_app:2096;
    }
}

# HTTPS：网站/面板/订阅
server {
    listen 8443 ssl;
    server_name __WEB_DOMAIN__;

    ssl_certificate
        /etc/nginx/certs/__WEB_DOMAIN__.pem;
    ssl_certificate_key
        /etc/nginx/certs/__WEB_DOMAIN__.key;

    ssl_protocols TLSv1.2 TLSv1.3;
    # Docker 内嵌 DNS，/mam 使用变量 proxy_pass 时需要运行时解析
    resolver 127.0.0.11 valid=60s;

    # 如需 nginx 直接承载其他网站，取消注释并修改后端地址
    # location / {
    #     proxy_pass http://192.168.5.110:3000;
    #     proxy_http_version 1.1;
    #     proxy_set_header Host $host;
    #     proxy_set_header X-Real-IP $remote_addr;
    #     proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    #     proxy_set_header X-Forwarded-Proto https;
    # }

    location /3xui {
        proxy_pass http://3xui_app:2053;

        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location ^~ /3xuisub/ {
        proxy_http_version 1.1;

        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Host $http_host;
        proxy_set_header X-Forwarded-Port $server_port;
        proxy_set_header X-Forwarded-Proto $scheme;

        proxy_set_header Range $http_range;
        proxy_set_header If-Range $http_if_range;

        proxy_redirect off;

        proxy_pass http://3xui_app:2096;
    }

    location ^~ /3xclash/ {
        proxy_http_version 1.1;

        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Host $http_host;
        proxy_set_header X-Forwarded-Port $server_port;
        proxy_set_header X-Forwarded-Proto $scheme;

        proxy_set_header Range $http_range;
        proxy_set_header If-Range $http_if_range;

        proxy_redirect off;

        proxy_pass http://3xui_app:2096;
    }

    # NAS 反代（按需修改后端域名/端口）
    location /mam {
        set $backend nas.chenlaoshi.pw;
        proxy_pass http://$backend:10011;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
SITEEOF

    sed -i "s|__WEB_DOMAIN__|${WEB_DOMAIN}|g" nginx/conf.d/default.conf
    info "nginx/conf.d/default.conf 生成完成（网站域名: ${WEB_DOMAIN}）"
}

# 生成占位首页（bind mount 会覆盖镜像自带页面，目录为空会 403）
generate_html() {
    if [ -f nginx/html/index.html ]; then
        info "nginx/html/index.html 已存在，保留现有文件"
        return 0
    fi

    cat > nginx/html/index.html << 'HTMLEOF'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Welcome</title>
    <style>
        body { font-family: sans-serif; text-align: center; padding-top: 15vh; color: #333; }
    </style>
</head>
<body>
    <h1>It works!</h1>
    <p>网站文件目录：nginx/html/</p>
</body>
</html>
HTMLEOF

    info "nginx/html/index.html 占位首页生成完成"
}

# 准备网站证书：已有则复用；缺失则生成自签名证书（仅供启动，需替换为真实证书）
prepare_certs() {
    local pem="nginx/certs/${WEB_DOMAIN}.pem"
    local key="nginx/certs/${WEB_DOMAIN}.key"

    if [ -f "$pem" ] && [ -f "$key" ]; then
        info "已存在证书 ${pem} / ${key}，跳过生成"
        return 0
    fi

    if [ -f "$pem" ] || [ -f "$key" ]; then
        warn "证书文件不完整（${WEB_DOMAIN}.pem / .key 缺其一），请手动补齐后重启 nginx"
        return 0
    fi

    if ! command -v openssl &> /dev/null; then
        if [ "$GEN_ONLY" -eq 1 ]; then
            warn "未检测到 openssl，跳过自签名证书生成"
            return 0
        fi
        info "正在安装 openssl..."
        if [ "$PKG_MGR" = "apt" ]; then
            apt-get update -y
            DEBIAN_FRONTEND=noninteractive apt-get install -y openssl
        else
            $PKG_MGR install -y openssl
        fi
    fi

    info "正在生成自签名证书: ${WEB_DOMAIN} ..."
    if ! openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
        -keyout "$key" -out "$pem" \
        -subj "/CN=${WEB_DOMAIN}" \
        -addext "subjectAltName=DNS:${WEB_DOMAIN}" > /dev/null 2>&1; then
        # 老版本 openssl（<1.1.1）不支持 -addext，退化为不带 SAN 生成
        openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
            -keyout "$key" -out "$pem" \
            -subj "/CN=${WEB_DOMAIN}" > /dev/null 2>&1
    fi
    chmod 600 "$key"
    chmod 644 "$pem"
    SELF_SIGNED=1

    warn "已生成自签名证书（浏览器会告警），请尽快替换为真实证书："
    warn "  ${pem} / ${key}，替换后执行: docker compose exec nginx nginx -s reload"
}

# 校验 compose 配置并启动，等待 nginx 就绪后做 nginx -t
start_compose() {
    info "正在校验 compose 配置..."
    if ! docker compose config -q; then
        error "docker-compose.yml 校验失败！"
        exit 1
    fi

    info "正在启动 Docker Compose 服务..."
    docker compose up -d

    info "等待 nginx 就绪并校验配置..."
    local ok=0
    for _ in $(seq 1 15); do
        if docker compose exec -T nginx nginx -t > /dev/null 2>&1; then
            ok=1
            break
        fi
        sleep 2
    done

    if [ "$ok" -eq 1 ]; then
        info "nginx 配置校验通过"
    else
        error "nginx 配置校验失败，最近日志如下："
        docker compose logs --tail=30 nginx || true
        exit 1
    fi

    docker compose ps
}

# 获取公网IP地址
get_public_ip() {
    curl -s --connect-timeout 5 ifconfig.me 2>/dev/null || \
    curl -s --connect-timeout 5 ipinfo.io/ip 2>/dev/null || \
    curl -s --connect-timeout 5 icanhazip.com 2>/dev/null || \
    echo "无法获取公网IP"
}

# 显示安装信息
show_info() {
    local public_ip
    public_ip=$(get_public_ip)

    echo ""
    info "=========================================="
    info "安装完成！（3x-ui + Nginx SNI 分流）"
    info "=========================================="
    echo ""
    info "对外端口: 80 (HTTP) / 443 (SNI 分流入口) / 8443 (HTTPS 网站)"
    info "面板地址: http://${public_ip}/3xui"
    info "          https://${WEB_DOMAIN}:8443/3xui （需域名解析到本机）"
    info "订阅地址: https://${WEB_DOMAIN}:8443/3xuisub/"
    info "代理入口: 443 端口，SNI=${SNI_DOMAIN} 的流量透传给 Xray"
    echo ""

    if [ "$FRESH_DB" -eq 1 ]; then
        warn "全新数据库，首次使用请在面板中完成以下设置："
        warn "  1. 立即修改默认用户名/密码（admin/admin）！"
        warn "  2. 面板设置：面板路径 /3xui、面板端口 2053；订阅路径 /3xuisub/、订阅端口 2096"
        warn "     （nginx 按原路径转发，面板路径必须与 location 一致）"
        warn "  3. 为 SNI 伪装域名对应的入站配置 TLS 证书（nginx 只透传，不解密）"
        echo ""
    fi

    if [ "$SELF_SIGNED" -eq 1 ]; then
        warn "当前 8443 使用自签名证书，请替换 nginx/certs/${WEB_DOMAIN}.pem / .key 为真实证书"
        echo ""
    fi

    info "查看日志: docker compose logs -f"
    info "校验配置: docker compose exec nginx nginx -t"
    info "重载配置: docker compose exec nginx nginx -s reload"
    info "停止服务: docker compose down"
    echo ""
}

# 主函数
main() {
    parse_args "$@"
    cd "$SCRIPT_DIR"

    if [ "$GEN_ONLY" -eq 0 ]; then
        info "开始执行 3x-ui + Nginx 自动安装脚本（SNI 分流版）..."
        check_root
        detect_os
        ensure_prerequisites
        install_docker
        check_docker
        configure_firewall
    else
        info "仅生成配置模式（-g）：不安装 Docker、不启动服务"
    fi

    prepare_dirs
    generate_compose
    fix_db_mount
    generate_nginx_conf
    generate_site_conf
    generate_html
    prepare_certs

    if [ "$GEN_ONLY" -eq 1 ]; then
        info "配置生成完成，目录: ${SCRIPT_DIR}"
        info "确认无误后可执行: sudo bash setup-nginx.sh（或 docker compose up -d）"
        return 0
    fi

    # 启动前判断是否全新数据库（容器首次启动才会生成 x-ui.db）
    if [ ! -f db/x-ui.db ] && [ ! -f 3x-ui/db/x-ui.db ]; then
        FRESH_DB=1
    fi

    start_compose
    show_info
}

# 执行主函数
main "$@"
