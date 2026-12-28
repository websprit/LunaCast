# 在 Linux 虚拟机上部署邀请制会议

[English](README.md) · [浏览器使用指南](../../docs/meeting-guide.zh-CN.md)

在一台主机上运行单 worker SFU 和本地邀请数据库。Nginx 托管浏览器客户端，只代理四个固定路径。签票服务与 SFU 使用不同的系统账号，只有签票服务持有 Ed25519 私钥。虚拟机无需安装容器环境。

## 开会与管理成员

通过已认证的 SSH 会话在虚拟机上执行下列命令。请为每次会议使用新的房间号，房间号和成员 ID 由 1 至 32 个英文字母、数字、`_` 或 `-` 组成。会议默认有效 4 小时，`--lifetime` 可设为 120 至 86400 秒。

```sh
sudo lunacast-meeting create standup_01
sudo lunacast-meeting invite standup_01 alice --role presenter
sudo lunacast-meeting invite standup_01 bob --role viewer
sudo lunacast-meeting status standup_01
```

1. `create` 只显示一次全房共享的媒体密钥。每次 `invite` 只显示一次个人邀请码。数据库仅保留它们的摘要。不要写入聊天记录、链接、工单或日志。邀请码也用于续签，任何持有副本的人在撤销或过期前均能以该成员身份入会。

2. 保密会议首次成功签票后锁定名单。请先邀请所有人，再向各自的接收者发送 `https://meet.example.com/meeting.html?room=standup_01` 和对应的 UID。单独私密分发每人的邀请码，另用经过身份验证的渠道分发媒体密钥。两者都在页面中输入。复制会议链接只包含房间号。

3. 旁听者只能接收。发言者可在本人名下发布摄像头、麦克风和屏幕。两种角色均无 SFU 管理权限，门户不授予录制器、机器人、隐藏成员或管理员权限。应用无法阻止参会者在应用外录屏。

4. 每张票到期前浏览器会重新检查成员资格并重连，期间会短暂中断。麦克风和摄像头开关状态保留，屏幕共享需手动重新开启。密钥缺失或错误时，官方页面在采集设备前停止。SFU 检查签名中的轨道策略，无法证明修改过的客户端确实加密了内容。

```sh
sudo lunacast-meeting revoke standup_01 alice
sudo lunacast-meeting status standup_01
sudo lunacast-meeting sync
```

**移除保密会议中的任一成员会结束整场会议。** 请新建房间，只向剩余成员发放独立新密钥和新邀请码。密钥泄露或角色变化也按此处理。旧成员仍可能保留过去接收的内容。正常结束会议用 `sudo lunacast-meeting close ROOM`。仅当显式使用 `create ROOM --transport-only` 时，SFU 能看到明文媒体，也可以只移除一名成员。

撤销先在数据库中禁止签票，再由本机命令请求 SFU 持久化撤销并断开连接。命令非零退出或 `pendingKicks` 非零意味着旧会话仍可能有效，应暂停敏感内容分享，恢复服务后重试 `sync` 直至确认。已有票据最长 600 秒，另加 30 秒时钟容差。直接调用 SFU 管理接口不会更改成员名单，移除成员请统一使用此命令。

## Ubuntu 首次安装

在与目标架构匹配的 Linux 上从包含子模块的源码构建。目标机需安装 Python 3.10 以上版本、`python3-venv`、Nginx、OpenSSL 和 systemd。请从可信目录安装，以下示例使用仓库根目录和 Ubuntu 的 Nginx 组 `www-data`。

```sh
git submodule update --init --recursive
moon build --target native --release cmd/lunacast
./scripts/build_web_wasm.sh
sudo useradd --system --user-group --no-create-home --home-dir /var/lib/lunacast --shell /usr/sbin/nologin lunacast
sudo useradd --system --user-group --no-create-home --home-dir /var/lib/lunacast-issuer --shell /usr/sbin/nologin lunacast-issuer
sudo install -d -m 0700 -o lunacast -g lunacast /var/lib/lunacast
sudo install -d -m 0700 -o lunacast-issuer -g lunacast-issuer /var/lib/lunacast-issuer
sudo install -d -m 0750 -o root -g lunacast /etc/lunacast /etc/lunacast/secrets
sudo install -d -m 0750 -o root -g lunacast-issuer /etc/lunacast-issuer
sudo install -d -m 0755 /srv/lunacast/web /opt/lunacast-issuer
sudo install -m 0755 _build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe /usr/local/bin/lunacast
sudo install -m 0644 web/meeting.html web/lunacast_wasm.wasm web/audio*.js web/camera*.js web/e2ee_crypto.js web/key*.js web/luna*.js web/meeting*.js web/sliding_fec.js web/video_reorder.js /srv/lunacast/web/
sudo install -m 0644 deploy/meeting/issuer.py /opt/lunacast-issuer/
sudo install -m 0755 deploy/meeting/manage.py /opt/lunacast-issuer/
sudo ln -s /opt/lunacast-issuer/manage.py /usr/local/sbin/lunacast-meeting
sudo python3 -m venv /opt/lunacast-issuer/venv
sudo /opt/lunacast-issuer/venv/bin/pip install --only-binary=:all: gunicorn==27.0.1
```

在虚拟机上首次生成独立随机密钥。以下命令拒绝覆盖已有文件。SFU 账号无权读取签票私钥，签票服务账号无权读取管理凭据。请对两个状态目录和密钥做加密备份。

```sh
sudo bash -eu <<'SETUP'
umask 077
set -C
openssl rand -hex 32 > /etc/lunacast-issuer/seed
chown lunacast-issuer:lunacast-issuer /etc/lunacast-issuer/seed
chmod 0400 /etc/lunacast-issuer/seed
cd /etc/lunacast/secrets
openssl rand -hex 32 > cluster-secret
openssl rand -hex 32 > cert-seed
openssl rand -hex 32 > admin-token
openssl rand -hex 32 > metrics-token
runuser -u lunacast-issuer -- /usr/local/bin/lunacast token --print-ed25519-pub --secret-file=/etc/lunacast-issuer/seed > auth-jwt-ed25519-pub
chown root:lunacast cluster-secret cert-seed admin-token metrics-token auth-jwt-ed25519-pub
chmod 0640 cluster-secret cert-seed admin-token metrics-token auth-jwt-ed25519-pub
SETUP
sudo -u lunacast /usr/bin/python3 -B /opt/lunacast-issuer/manage.py init-journal /var/lib/lunacast/revocations.log
sudo lunacast-meeting init --max-rooms 4 --max-members 8
```

## HTTPS 与 systemd

在站点、ACME 和两个服务文件中，将所有 `meet.example.com` 替换为同一个规范主机名或虚拟机的固定公网 IPv4 地址。页面、来源白名单及签发者使用相同 HTTPS 来源，受众为 `https://HOST:4433/moq`。两端的限额需要保持一致。下例按小型虚拟机设置，通用模板的默认值是 32 个房间、每房 32 人、256 个连接。

向用户开放 TCP 443 用于 HTTPS 和 WSS，UDP 4433 用于 WebTransport。TCP 80 仅用于 HTTP-01 证书验证。8080、8443 仅限本机。保持集群、Gossip、数据库和演示门户端口关闭。云端规则和主机过滤都要核对 IPv4、IPv6、其他既有站点及 SSH 管理通道。上游要做 UDP 和握手保护，并监控流量开销。

请先设置 `HOST`。示例使用公网 IP 和 [Certbot 短期证书](https://letsencrypt.org/2026/03/11/shorter-certs-certbot)。使用支持 webroot 的 Certbot 5.4 或以上版本，保留 ACME 验证目录并启用续期定时器。使用域名时将 IP 和短期证书选项改为 `-d "$HOST"`。保留已有的其他站点。

```sh
HOST=192.0.2.10  # Replace this documentation address
sudo install -d -m 0755 /var/www/letsencrypt/.well-known/acme-challenge
sed "s/meet\.example\.com/$HOST/g" deploy/meeting/acme.conf | sudo tee /etc/nginx/sites-available/lunacast-acme >/dev/null
sudo ln -s /etc/nginx/sites-available/lunacast-acme /etc/nginx/sites-enabled/lunacast-acme
sudo nginx -t && sudo systemctl reload nginx
sudo certbot certonly --preferred-profile shortlived --ip-address "$HOST" --webroot -w /var/www/letsencrypt --dry-run
sudo certbot certonly --preferred-profile shortlived --ip-address "$HOST" --webroot -w /var/www/letsencrypt --deploy-hook '/usr/sbin/nginx -t && /usr/bin/systemctl reload nginx'
sudo certbot renew --cert-name "$HOST" --dry-run --run-deploy-hooks
```

安装系统服务，在两个本机上游均就绪后加载 HTTPS 站点。若已有默认 TLS 站点，采用 IP 证书时请核对无 SNI 客户端实际接收到的证书。仅使用 IPv4 时可移除 IPv6 监听配置。

```sh
sudo install -m 0600 deploy/systemd/lunacast.env.example /etc/lunacast/lunacast.env
sed -e "s/meet\.example\.com/$HOST/g" -e 's/--max-rooms-per-node=32/--max-rooms-per-node=4/' -e 's/--max-participants-per-room=32/--max-participants-per-room=8/' -e 's/--max-client-connections=256/--max-client-connections=32/' deploy/systemd/lunacast.service | sudo tee /etc/systemd/system/lunacast.service >/dev/null
sed "s/meet\.example\.com/$HOST/g" deploy/meeting/lunacast-issuer.service | sudo tee /etc/systemd/system/lunacast-issuer.service >/dev/null
sed "s/meet\.example\.com/$HOST/g" deploy/meeting/nginx.conf | sudo tee /etc/nginx/sites-available/lunacast >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now lunacast.service lunacast-issuer.service
curl -fsS http://127.0.0.1:8080/readyz
sudo -u www-data curl -fsS --unix-socket /run/lunacast-issuer/api.sock -H "Host: $HOST" -H "X-Forwarded-Proto: https" http://localhost/api/config
sudo ln -s /etc/nginx/sites-available/lunacast /etc/nginx/sites-enabled/lunacast
sudo nginx -t && sudo systemctl reload nginx
curl -fsS "https://$HOST/api/config"
curl -fsS "https://$HOST/certificate.sha256"
```

## 在已有站点的 `/meeting/` 下共用 443 端口

在可信的共享站点上，向签票服务单元添加 `Environment=MEETING_PATH_PREFIX=/meeting` 并重启签票服务。`MEETING_ORIGIN=https://HOST`、SFU 允许的来源和 JWT 签发者保持不变。路径前缀默认为空。不同路径可分开路由，同一主机上的各应用仍共享浏览器来源。

将 `/meeting` 重定向到 `/meeting/`，在该路径提供 `meeting.html`，并在同一前缀下提供它引用的 JS 和 Wasm 文件。在已有 HTTPS 站点中，为 [nginx.conf](nginx.conf) 的四个精确匹配位置添加 `/meeting` 前缀。保留原有上游路径、方法限制、Origin 检查、限流和安全响应头，拒绝 `/meeting/` 下其他路径。在该站点的全部 HTTPS 和 HTTP/3 入口应用相同路由，保留原站点根路径和 API。

核对 `https://HOST/meeting/api/config` 返回的 `adminUrl=https://HOST/meeting`、`wsUrl=wss://HOST/meeting/ws` 和 `wtUrl=https://HOST:4433/moq`。测试[两台 SFU](../../docs/meeting-guide.zh-CN.md#两台-sfu-接入同一场会议)时，给两名测试成员都签发发言者邀请，在下方 Chrome 命令中追加 `--peer-site https://SECOND_HOST/meeting/ --both-presenters`。测试要求双向收到加密音视频。

## 部署验证、恢复与升级

- 核对 `development=false` 和 `requiresAccessCode=true`。用两张临时邀请进行通话，结束后关闭测试会议。仅代理 `/api/config`、`/api/token`、`/certificate.sha256` 和 `/ws`。公网地址不能访问管理接口。只在本机用独立指标凭据读取 `/metrics`。凭据不要出现在命令行中，不要启用请求体日志。

- 验证在线移除时，请使用一次性保密房，发言者为 `alice`，旁听者为 `bob`。先核对 HTTPS 目标地址。在有 Chrome 的可信工作站运行 `python3 scripts/e2e_chrome_invites.py --site "https://$HOST" --room "$ROOM" --mode wt --wait-for-revocation`，用 SSH 管道将建房、邀请 alice、邀请 bob 的三行输出依次送入标准输入。看到 `CHROME_READY_FOR_REVOCATION` 后，在另一个 SSH 终端使用相同房间号，于 40 秒内执行 `sudo lunacast-meeting revoke "$ROOM" alice`。应看到两端均断开，两个邀请码续签均返回 403。务必核对房间状态，测试中断时关闭该房间。

- 签票进程启动时检查数据库及原生签名程序。Linux 版 MoonBit 初始化时会创建查询网络接口名的 IPv4 套接字。通过 `PrivateNetwork`、`IPAddressDeny=any` 和 `SocketBindDeny=any` 限制网络，签票服务绑定文件系统中的 Unix 套接字。保留文件系统隔离及禁止登录的系统账号。

- 对 SQLite 做一致性备份并保留只追加的撤销日志。监控待踢请求、签票失败、证书有效期及日志容量，在远低于 64 MiB 上限时告警。缺失或损坏需要排查，禁止重新初始化覆盖旧状态，也不要沿用旧公钥回滚到更早的快照。撤销记录至少保留至相关令牌全部过期并加上时钟容差。状态丢失时，停止签票、排空会话、更换签票密钥对并在新房间重新邀请。

- SFU、签票服务、网页和 Wasm 应同步升级。旧令牌重新签发，匹配 `iss`、`aud`、`nbf` 和 `exp`。不同环境独立使用签名密钥。变更 IP 时需重新申请证书并同步修改来源。单机没有故障切换能力，不能将独立单机实例简单轮询为一个会议。
