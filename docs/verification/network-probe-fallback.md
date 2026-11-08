# 公网 IPv4 入口阻断取证与备用端点处置

日期：2026-11-08。范围：本机当前网络、真实端点可达性；不是人工交互验收，也不代表其他网络。

## 现象

关闭代理软件后，当前状态持续显示“公网 IPv4 查询失败”，错误类别为“安全连接失败（tls）”或“连接失败（connection）”；IPv6 出口仍能正常确认，本机地址、接口、网关、DNS、系统代理配置采集正常。历史记录连续多轮的 v4 为 `failed`、v6 为 `confirmed`，最后成功确认的 v4 时间与关闭代理的时间吻合；代理开启期间 v4 可正常确认。应用自身的 probe 代码、地址族校验和错误分类均按预期工作（同样的代码在有代理时可成功）。

## 取证

以下地址除特别说明外均为公开服务端点地址，不记录本机公网地址。

1. DNS 未被污染：系统 DNS、`223.5.5.5`、`119.29.29.29` 与 AliDNS DoH 对 `api.ipify.org` 均返回同一组 Cloudflare 地址：`104.26.13.205`、`104.26.12.205`、`172.67.74.152`。
2. IP 级阻断：对上述三个地址的 80／443／22 端口，TCP 连接均被立即重置（curl 报 `Could not connect`／`Recv failure: Connection reset by peer`，耗时 74–85 ms）。
3. 对照可达：同网段 `104.26.12.1`／`104.26.13.1`／`104.26.14.1`／`104.26.15.1` 的 443 端口可连接；`104.16.184.241`／`104.16.185.241` 可连接，`icanhazip.com` 正常回显。
4. 域名与 TLS 未被封：把 `api.ipify.org` 解析到一个可达的 Cloudflare 地址（`--resolve` 到 `104.16.185.241`），HTTPS 返回 200 与合法 IPv4 回显；反向把可达 Cloudflare 地址配上 `api.ipify.org` 的 SNI/Host 同样成功。说明阻断发生在 ipify 当前 DNS 答案对应的入口 IP，而不是域名 SNI、证书或 API 语义。
5. IPv6 正常：`api6.ipify.org` 解析到 `2607:f2d8:1:3c::4`，请求返回 200 与合法 IPv6 回显。
6. 备用端点实测：`ipv4.icanhazip.com`（A 记录 `104.16.185.241`／`104.16.184.241`，无 AAAA）连续 10/10 成功；`ipv6.icanhazip.com`（仅有 AAAA）成功。两者均为 Cloudflare 链路，实测回显的 IPv4 出口与 ipify（经 Cloudflare）一致；`api-ipv4.ip.sb` 的 DNS 答案包含被阻断的 `104.26.12.0/22` 地址，因此不选。
7. 出口语义提醒：同一台 Mac 访问不同目的地的公网回显可能不同（实测 Cloudflare 路径、电信路径与 Google 路径回显过不同 IPv4 出口）。因此备用端点必须选同一路由链路，否则历史会把“目标分流出口不同”记成出口地址跳变。

结论：不是 DNS 污染、不是域名被封、不是应用 bug，而是本机网络到 ipify IPv4 当前 Cloudflare 入口 IP 的 TCP 被重置。具体由链路中哪台设备重置无法仅凭本机区分（可能是运营商、校园网或跨境过滤）。

## 处置

- `Family.endpoints` 给出分族端点顺序：v4 `https://api.ipify.org` → `https://ipv4.icanhazip.com`；v6 `https://api6.ipify.org` → `https://ipv6.icanhazip.com`。
- 只在首选失败时尝试一次备用端点；成功即停止。全部失败才记录失败，返回最后一个失败结果及其实际端点。
- 备用端点沿用同一套 HTTPS 长度、地址族、公网性和超时校验，回退不能绕过地址族验证。
- `ProbeResult.endpoint` 记录实际使用的端点。端点不进入变化指纹；只有地址或状态变化才新增历史，因此仅端点切换不会产生无意义的历史行。
- 代价：失败时每族多一次短时请求，单族最坏约 16 秒；不做密集重试。访问域名由 2 个增至 4 个，README 与设计文档已同步。
- 版本：`1.0.1`。

## 验证

- 单元测试 39 项通过，新增覆盖：首选失败回退、首选成功不回退、全部失败返回最后错误与端点、回退不能绕过地址族校验、空端点列表直接失败。
- 真实网络自检（隔离目录，不碰正式历史）：

  ```sh
  ./scripts/build-app.sh
  ./dist/IP\ Record.app/Contents/MacOS/IPRecord --self-check "$PWD/.artifacts/shell-check-fallback"
  ```

  结果：`v4_status=confirmed`（endpoint=`https://ipv4.icanhazip.com`）、`v6_status=confirmed`（endpoint=`https://api6.ipify.org`）、`public_requests=2`、`storage_error=none`。`public_requests` 按逻辑探测任务计数（每族一次）；本次 v4 主端点失败后实际发出两次 HTTP 请求，v6 主端点成功只发出一次。
- 限制：只在本机当前网络实测；阻断设备的归属未确认；供应商地址与可用性会变化；未做长时间稳定性、代理开启／关闭切换和再次登录的完整回归。若两个端点都失败，应用仍按原设计保留上次成功事实，不冒充当前确认。