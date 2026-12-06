# 3x-ui + Nginx 流量分流说明

`docker-compose.yml` 中的部署方式：**3x-ui 不直接暴露端口，所有流量先进 Nginx，在 443 端口按 TLS 握手中的 SNI 分流**。代理流量透传给 3x-ui（Xray），普通网页流量转给 Nginx 自己的 HTTPS 服务。

## 整体架构

```
                        TCP 443
客户端 ────────────────────► nginx 容器
                              stream 层，ssl_preread on
                              （只读取 ClientHello 的 SNI，不解密/不终结 TLS）
                                 │
                 ┌───────────────┴────────────────┐
   SNI = docs.qq.com                    其他 SNI / 无 SNI（default）
                 │                                │
                 ▼                                ▼
          3xui:443（Xray 入站）          127.0.0.1:8443（nginx 自身 http ssl）
          TLS 由 3x-ui 内部的证书处理      us.chenlaoshi.pw 证书
                                           │
                          ┌────────────┬───┴────────┬─────────────┐
                          ▼            ▼            ▼             ▼
                      /3xui        /3xuisub/    /3xclash/        /mam
                  3xui_app:2053  3xui_app:2096 3xui_app:2096  nas...:10011
                    （面板）       （订阅）      （订阅）      （NAS 反代）
```

- **3xui 容器**：compose 里只 `expose` 443/2053/2096，不发布端口，外部无法直连，必须经过 Nginx。
- **nginx 容器**：发布 `80`、`443`、`8443`；`443` 是分流入口，`8443` 是内部网页服务的 HTTPS 监听（同时也被发布到宿主机）。
- 两个容器都在 `proxy` 这个 bridge 网络上，按服务名 / 容器名互相访问（`3xui`、`3xui_app` 均可解析）。

## 第一层：stream 按 SNI 分流（nginx/nginx.conf）

```nginx
stream {
    map $ssl_preread_server_name $backend {
        docs.qq.com       xray_backend;

       # www.example.com   web_backend;
       # blog.example.com  web_backend;
       # panel.example.com web_backend;
       # sub.example.com   web_backend;

       # default           reject_backend;
	default		   web_backend;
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
```

要点：

- `ssl_preread on` 只读取 TLS ClientHello 里的 SNI，**Nginx 不参与代理流量的 TLS 握手**，证书由 3x-ui 面板中对应入站的证书配置决定。
- `docs.qq.com` 是目前的伪装/代理域名：该 SNI 的流量原样透传到 `3xui:443`，由 Xray 处理 VLESS/VMess/Trojan 等入站。
- `default web_backend`：没有匹配到域名（包括未携带 SNI 的连接）时走普通网页服务。想隐藏服务器、拒绝未知 SNI，改成 `default reject_backend;`（`127.0.0.1:9` 是丢弃端口）。
- `proxy_connect_timeout 5s` / `proxy_timeout 1h`：连接超时短、转发超时长，适合长连接代理。
- 新增分流域名时，在 `map` 中加一行 `<域名> web_backend;` 或 `<域名> xray_backend;` 即可。
- 依赖官方 `nginx:alpine` 自带的 `--with-stream` 模块，不需要额外安装。

## 第二层：http 按路径反代（nginx/conf.d/default.conf）

`http` 块通过 `include /etc/nginx/conf.d/*.conf;` 加载站点配置。当前 `nginx/default.conf` 的内容在部署时需要放到 `nginx/conf.d/` 目录下才会被加载。

- **80 端口**：明文 HTTP，同样反代 `/3xui`（面板）和 `/3xuisub/`（订阅）两个路径。
- **8443 端口（ssl）**：服务 `us.chenlaoshi.pw`，证书为 `/etc/nginx/certs/us.chenlaoshi.pw.pem` / `.key`。

| 路径 | 反代目标 | 用途 |
| --- | --- | --- |
| `/3xui` | `http://3xui_app:2053` | 3x-ui 管理面板 |
| `/3xuisub/` | `http://3xui_app:2096` | 订阅服务 |
| `/3xclash/` | `http://3xui_app:2096` | 订阅服务（clash 路径，仅 8443） |
| `/mam` | `http://nas.chenlaoshi.pw:10011` | NAS 反代 |

其他细节：

- 8443 的 server 块里有 `resolver 127.0.0.11 valid=60s;`，这是 Docker 内嵌 DNS；因为 `/mam` 使用变量 `$backend` 做 `proxy_pass`，Nginx 需要在运行时解析域名。
- `/3xuisub/`、`/3xclash/` 转发时保留了 `Host`、`X-Forwarded-*` 和 `Range`/`If-Range` 头，便于订阅客户端断点续传。
- 如果要让 Nginx 直接承载其他网站，在 `conf.d` 里新增 `server` 块并在 stream 的 `map` 中把对应域名指向 `web_backend`；被注释的 `location /`（转发到 `192.168.5.110:3000`）就是示例。

## 卷挂载与端口（docker-compose.yml）

| 宿主机 | 容器 | 说明 |
| --- | --- | --- |
| `./3x-ui/db/` | `/etc/x-ui/` | 3x-ui 数据库与配置 |
| `./nginx/nginx.conf` | `/etc/nginx/nginx.conf` | stream + http 主配置（只读） |
| `./nginx/conf.d` | `/etc/nginx/conf.d` | 站点配置（只读） |
| `./nginx/html` | `/usr/share/nginx/html` | 静态网站文件 |
| `./nginx/certs` | `/etc/nginx/certs` | 网页面证书（只读） |
| `./nginx/logs` | `/var/log/nginx` | 访问/错误日志 |
| 宿主机 80 / 443 / 8443 | nginx | 对外端口 |
| 3xui 443 / 2053 / 2096 | — | 仅容器网络内暴露，不发布到宿主机 |

## 另一种部署方式（不用 Nginx）

`docker-compose-single.yml` 和 `setup-linux.sh` / `setup-debian.sh` 生成的是单容器方案：3x-ui 直接把 `443`、`2096`、`2053` 映射到宿主机，没有 SNI 分流。此时面板和代理共用 443，不能在同一端口再挂其他网站。

## 常用运维命令

```bash
# 从本目录启动
docker compose up -d

# 校验 nginx 配置
docker compose exec nginx nginx -t

# 重载配置
docker compose exec nginx nginx -s reload

# 查看分流命中情况（日志在 ./nginx/logs 下）
docker compose exec nginx tail -f /var/log/nginx/access.log /var/log/nginx/error.log
```