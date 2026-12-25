# 自建直播源中转（vps_relay）

在 VPS 上把上游直播流转成**自己控制码率**的 HLS，供 TVLive App 当线路使用。

## 架构

```
上游直播流(m3u8) ──FFmpeg 转码──> 双档 HLS ──nginx──> App
                  540p 800kbps ≈110KB/s  ←主档
                  360p 400kbps ≈ 58KB/s  ←保底档
```

- master playlist（index.m3u8）带两个档位，App 端 ExoPlayer 的 ABR 按实时带宽自动切换——弱网自动降到 360p，网络好转升回 540p。
- 每频道限 1 核 CPU（systemd CPUQuota），1 核 VPS 能稳定跑 2~3 个频道。
- HLS 分片 4 秒，列表保留 6 片，旧分片自动删除（不占磁盘）。
- 源断了 systemd 每 5 秒自动拉起重连。

## 部署（Ubuntu/Debian）

1. 上传本目录的 `install.sh` 和 `channels.conf` 到 VPS（先把 `channels.conf.example` 复制为 `channels.conf` 并填好频道和上游源）：

   ```bash
   scp vps_relay/install.sh vps_relay/channels.conf root@VPS的IP:/root/
   ```

2. 在 VPS 上执行：

   ```bash
   cd /root && chmod +x install.sh && ./install.sh
   ```

3. 脚本结束会逐个检查频道是否就绪，输出播放地址。

## App 侧配置

设置页"直播源列表"加一条（同名频道连续多条即多线路，**自建这条放该频道第一条 = 最快线路**）：

```json
{"name":"CCTV13(自建)","url":"http://VPS的IP/hls/cctv13/index.m3u8","group":"央视"}
```

## 日常运维

```bash
systemctl restart 'tvrelay@*'        # 改了 /etc/tvrelay/channels.conf 后重启生效
journalctl -u tvrelay@cctv13 -f      # 看某频道转码日志
systemctl stop tvrelay@cctv1         # 停某频道
./install.sh uninstall               # 卸载（配置与数据保留）
```

## 注意事项

- **先测线路**：部署前先在本地下载 VPS 上的文件测速。VPS→你家实际只有 200~400KB/s 的话，中转不会比直连源快——这种情况下自建源的价值在于**码率可控、分片平滑**，而不是提速。
- **流量与带宽**：每个观看者每频道占一档 ≈ 110KB/s（540p）。只自己看压力很小；VPS 月流量按 110KB/s × 86400s ≈ 8.2GB/天/频道估算。
- **防盗链**：nginx 配置里预留了 Referer 校验（App 会带 `Referer: https://tv.cctv.com/`），默认注释，需要时取消注释并 `systemctl reload nginx`。注意这不是强安全，更稳妥的做法是在 URL 里带长随机路径前缀。
- **合规**：仅供个人观看自用，不要公开分享给多人使用。
