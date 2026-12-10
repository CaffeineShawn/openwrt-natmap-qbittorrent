#!/bin/sh
# NATMap 通知脚本:打洞映射建立/变化时,把公网 IP/端口同步到 qBittorrent。
# 部署:复制到 OpenWrt 的 /root/natmap/ 下,替换下面 4 个占位符,
# 并 chmod 700(文件内是明文密码,仅 root 可读)。

QB_HOST='<PC_LAN_IP>'
QB_PORT='<WEBUI_PORT>'
QB_USER='<USERNAME>'
QB_PASS='<PASSWORD>'

PUBLIC_IP=$1
PUBLIC_PORT=$2
COOKIE=$(mktemp)

curl -s -m 10 -c "$COOKIE" -H "Referer: http://$QB_HOST:$QB_PORT" \
  --data-urlencode "username=$QB_USER" --data-urlencode "password=$QB_PASS" \
  "http://$QB_HOST:$QB_PORT/api/v2/auth/login" >/dev/null

curl -s -m 10 -b "$COOKIE" -H "Referer: http://$QB_HOST:$QB_PORT" \
  --data "json={\"listen_port\":$PUBLIC_PORT,\"announce_ip\":\"$PUBLIC_IP\",\"current_network_interface\":\"<NIC_ID>\",\"current_interface_address\":\"\",\"enable_multi_connections_from_same_ip\":true}" \
  "http://$QB_HOST:$QB_PORT/api/v2/app/setPreferences" >/dev/null

rm -f "$COOKIE"
logger -t natmap-qb "qB listen_port set to $PUBLIC_PORT, announce_ip $PUBLIC_IP, iface ethernet dual-stack"
