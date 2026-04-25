#!/bin/bash
# ============================================================
#  SERVER 2 — Точка выхода (Xray exit node)
#  Запускать от root: bash server2_install.sh
# ============================================================

set -e
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }

[ "$EUID" -ne 0 ] && err "Запускай от root (sudo bash server2_install.sh)"

# ─── НАСТРОЙКИ — ЗАПОЛНИ ДО ЗАПУСКА ───────────────────────
SERVER1_IP=""      # Внешний IP Server 1 (для файрвола)
XRAY_PORT=8443     # Порт для приёма соединений от Server 1
UUID_TUNNEL=""     # UUID_TUNNEL из вывода server1_install.sh
# ───────────────────────────────────────────────────────────

[ -z "$SERVER1_IP" ]  && err "Заполни SERVER1_IP в скрипте"
[ -z "$UUID_TUNNEL" ] && err "Заполни UUID_TUNNEL из вывода server1_install.sh"

log "Обновляю систему..."
apt-get update -qq && apt-get upgrade -y -qq

log "Устанавливаю зависимости..."
apt-get install -y -qq curl wget ufw

# ─── UFW ───────────────────────────────────────────────────
log "Настраиваю файрвол..."
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow ssh

# Принимаем Xray только с IP Server 1
ufw allow from "$SERVER1_IP" to any port "$XRAY_PORT" proto tcp comment "Xray from Server1"

ufw --force enable
log "Файрвол: порт $XRAY_PORT открыт только для $SERVER1_IP"

# ─── XRAY ──────────────────────────────────────────────────
log "Устанавливаю Xray..."
bash -c "$(curl -sL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

log "Создаю конфиг Xray..."
cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": {
    "loglevel": "warning",
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log"
  },
  "inbounds": [
    {
      "port": $XRAY_PORT,
      "listen": "0.0.0.0",
      "protocol": "vless",
      "settings": {
        "clients": [
          { "id": "$UUID_TUNNEL", "comment": "server1-tunnel" }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp"
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls"]
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {
        "domainStrategy": "UseIPv4"
      }
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "block"
      },
      {
        "type": "field",
        "outboundTag": "direct",
        "network": "tcp,udp"
      }
    ]
  }
}
EOF

mkdir -p /var/log/xray
systemctl enable xray
systemctl restart xray

# ─── ПРОВЕРКА IP FORWARDING ────────────────────────────────
log "Проверяю IP forwarding..."
if ! grep -q "net.ipv4.ip_forward=1" /etc/sysctl.conf; then
  echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf
  sysctl -p -q
fi

# ─── ВЫВОД РЕЗУЛЬТАТОВ ─────────────────────────────────────
MY_IP=$(curl -s https://api.ipify.org 2>/dev/null || echo "не удалось определить")

echo ""
echo -e "${GREEN}════════════════════════════════════════════════════${NC}"
echo -e "${GREEN}  SERVER 2 УСТАНОВЛЕН УСПЕШНО!${NC}"
echo -e "${GREEN}════════════════════════════════════════════════════${NC}"
echo ""
echo -e "  Внешний IP:   ${YELLOW}$MY_IP${NC}  ← его будут видеть сайты"
echo -e "  Xray порт:    ${YELLOW}$XRAY_PORT${NC} (принимает только от $SERVER1_IP)"
echo -e "  UUID туннеля: ${YELLOW}$UUID_TUNNEL${NC}"
echo ""
echo -e "${GREEN}Статус сервисов:${NC}"
systemctl is-active --quiet xray && echo -e "  xray: ${GREEN}running${NC}" || echo -e "  xray: ${RED}FAILED${NC}"
echo ""
echo -e "${YELLOW}Проверка туннеля (выполни на Server 1 после настройки клиента):${NC}"
echo "  curl -x socks5://127.0.0.1:1080 https://api.ipify.org"
echo "  Должен вернуть: $MY_IP"
echo ""
