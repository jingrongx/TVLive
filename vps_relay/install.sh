#!/usr/bin/env bash
# ============================================================
# TVLive 自建直播源中转（VPS 一键部署）
# 功能：FFmpeg 转码控码率（540p@800k + 360p@400k 双档）→ HLS → nginx 分发
# 适用：Ubuntu 20.04+ / Debian 11+（root 或 sudo 权限）
# 用法：
#   1. 编辑同目录 channels.conf，一行一个频道：频道名|源地址
#   2. ./install.sh
#   3. 播放地址：http://<VPS的IP>/hls/<频道名>/index.m3u8
# 卸载：./install.sh uninstall
# ============================================================
set -euo pipefail

CONF_DIR=/etc/tvrelay
WWW_DIR=/var/www/hls
RUN_SCRIPT=/usr/local/bin/tvrelay-run.sh
HERE="$(cd "$(dirname "$0")" && pwd)"
CHANNELS_CONF="$HERE/channels.conf"

if [[ "${1:-}" == "uninstall" ]]; then
    echo ">>> 停止并卸载所有 tvrelay 服务…"
    systemctl list-units --all 'tvrelay@*' --no-legend | awk '{print $1}' | \
        xargs -r systemctl stop
    systemctl list-unit-files 'tvrelay@*' --no-legend | awk '{print $1}' | \
        xargs -r systemctl disable
    rm -f /etc/systemd/system/tvrelay@.service "$RUN_SCRIPT" \
        /etc/nginx/sites-available/tvrelay /etc/nginx/sites-enabled/tvrelay
    systemctl daemon-reload
    systemctl reload nginx 2>/dev/null || true
    echo ">>> 已卸载（/var/www/hls 与 /etc/tvrelay 保留，如需清理请手动删除）"
    exit 0
fi

[[ $EUID -eq 0 ]] || { echo "请用 root 运行：sudo $0"; exit 1; }
[[ -f "$CHANNELS_CONF" ]] || { echo "缺少 $CHANNELS_CONF，请先按 channels.conf.example 填写频道"; exit 1; }

echo ">>> [1/5] 安装 ffmpeg 与 nginx…"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ffmpeg nginx

echo ">>> [2/5] 安装转码运行脚本 $RUN_SCRIPT…"
cat > "$RUN_SCRIPT" <<'EOS'
#!/usr/bin/env bash
# tvrelay-run.sh <频道名>：从 channels.conf 查源地址并转码为双档 HLS
set -euo pipefail
CH="$1"
CONF=/etc/tvrelay/channels.conf
SRC=$(grep -E "^${CH}\|" "$CONF" | head -1 | cut -d'|' -f2-)
[[ -n "$SRC" ]] || { echo "channels.conf 中找不到频道: $CH" >&2; exit 1; }
OUT=/var/www/hls/$CH
mkdir -p "$OUT"
# 双档位：
#   540p 800kbps + 音频64k ≈ 0.87Mbps ≈ 110KB/s（主档，弱网吃得住）
#   360p 400kbps + 音频64k ≈ 0.46Mbps ≈  58KB/s（保底档，极弱网不断流）
# App 端 ExoPlayer 的 ABR 会读 master playlist 自动在两档间切换
exec ffmpeg -nostdin -hide_banner -loglevel warning \
    -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 \
    -i "$SRC" \
    -filter_complex "[0:v]split=2[v1][v2];[v1]scale=960:540[v1out];[v2]scale=640:360[v2out]" \
    -map "[v1out]" -map 0:a:0? -map "[v2out]" -map 0:a:0? \
    -c:v:0 libx264 -preset veryfast -b:v:0 800k -maxrate:v:0 800k -bufsize:v:0 1600k \
    -c:v:1 libx264 -preset veryfast -b:v:1 400k -maxrate:v:1 400k -bufsize:v:1 800k \
    -c:a:0 aac -b:a:0 64k -c:a:1 aac -b:a:1 64k \
    -g 50 -keyint_min 50 -sc_threshold 0 \
    -f hls -hls_time 4 -hls_list_size 6 \
    -hls_flags delete_segments+append_list+omit_endlist+independent_segments \
    -master_pl_name index.m3u8 \
    -var_stream_map "v:0,a:0,name=540p v:1,a:1,name=360p" \
    -hls_segment_filename "$OUT/%v/seg_%06d.ts" \
    "$OUT/%v/stream.m3u8"
EOS
chmod +x "$RUN_SCRIPT"

echo ">>> [3/5] 安装频道源配置…"
mkdir -p "$CONF_DIR"
cp "$CHANNELS_CONF" "$CONF_DIR/channels.conf"
chmod 600 "$CONF_DIR/channels.conf"

echo ">>> [4/5] 配置 nginx HLS 分发…"
cat > /etc/nginx/sites-available/tvrelay <<'EOS'
# TVLive 自建源 HLS 分发
server {
    listen 80;
    server_name _;

    # 可选：只允许特定 Referer 访问（TVLive App 会带 Referer: https://tv.cctv.com/）
    # 取消下面注释即可挡住直接用浏览器摸地址的人（不是强安全）
    # if ($http_referer !~* ^https://tv\.cctv\.com/) { return 403; }

    location /hls/ {
        alias /var/www/hls/;
        add_header Cache-Control "no-cache";
        add_header Access-Control-Allow-Origin "*";
        types {
            application/vnd.apple.mpegurl m3u8;
            video/mp2t ts;
        }
    }
}
EOS
ln -sf /etc/nginx/sites-available/tvrelay /etc/nginx/sites-enabled/tvrelay
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl enable --now nginx
systemctl reload nginx

echo ">>> [5/5] 为每个频道创建并启动 systemd 服务…"
cat > /etc/systemd/system/tvrelay@.service <<'EOS'
[Unit]
Description=TV relay transcoder: %i
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/tvrelay-run.sh %i
# 流断了/源挂了自动拉起，间隔5秒
Restart=always
RestartSec=5
# 转码资源保护：单频道限1核
CPUQuota=100%

[Install]
WantedBy=multi-user.target
EOS
systemctl daemon-reload

FAILED=0
while IFS='|' read -r CH SRC; do
    CH=$(echo "$CH" | xargs)
    [[ -z "$CH" || "$CH" == \#* ]] && continue
    echo "    启动 tvrelay@$CH …"
    systemctl enable --now "tvrelay@$CH" || FAILED=1
done < "$CONF_DIR/channels.conf"

sleep 6
echo ""
echo "================ 状态检查 ================"
while IFS='|' read -r CH SRC; do
    CH=$(echo "$CH" | xargs)
    [[ -z "$CH" || "$CH" == \#* ]] && continue
    if curl -sf -o /dev/null "http://127.0.0.1/hls/$CH/index.m3u8"; then
        echo "  ✅ $CH  →  http://<VPS的IP>/hls/$CH/index.m3u8"
    else
        echo "  ❌ $CH 未就绪（查看日志：journalctl -u tvrelay@$CH -n 30）"
        FAILED=1
    fi
done < "$CONF_DIR/channels.conf"
echo ""
echo "TVLive App 配置里加直播源，格式（同名放一起，自建这条放最前=最快线路）："
echo '  {"name":"CCTV1(自建)","url":"http://<VPS的IP>/hls/cctv1/index.m3u8","group":"央视"}'
[[ $FAILED -eq 0 ]] || exit 1
