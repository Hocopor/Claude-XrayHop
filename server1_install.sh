#!/bin/bash
# ============================================================
#  SERVER 1 — Точка входа (Xray + REALITY, маскировка под ya.ru)
#  Запускать от root: bash server1_install.sh
#
#  Как это работает:
#  - Клиент подключается к Server 1 на порт 443
#  - DPI видит: SNI=ya.ru, сертификат настоящий (от Яндекса)
#  - TLS-хендшейк проксируется через реальный ya.ru
#  - Трафик идёт: Клиент → Server 1 → Server 2 → Интернет
# ============================================================

set -e
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }
info() { echo -e "${CYAN}[i]${NC} $1"; }

[ "$EUID" -ne 0 ] && err "Запускай от root (sudo bash server1_install.sh)"

# ─── НАСТРОЙКИ — ЗАПОЛНИ ДО ЗАПУСКА ───────────────────────
SERVER2_IP=""      # Внешний IP Server 2
SERVER2_PORT=8443  # Порт Xray на Server 2

# Сайт для маскировки — должен поддерживать TLSv1.3 и HTTP/2
# ya.ru отлично подходит: быстрый, стабильный, в белых списках
REALITY_DEST="www.ya.ru:443"
REALITY_SNI="www.ya.ru"

# UUID пользователей (оставь пустыми — сгенерируются автоматически)
UUID_USER1=""
UUID_USER2=""
UUID_USER3=""
UUID_USER4=""
UUID_USER5=""

# UUID для туннеля Server1 → Server2
UUID_TUNNEL=""
# ───────────────────────────────────────────────────────────

[ -z "$SERVER2_IP" ] && err "Заполни SERVER2_IP в скрипте"

log "Обновляю систему..."
apt-get update -qq && apt-get upgrade -y -qq

log "Устанавливаю зависимости..."
apt-get install -y -qq curl wget ufw openssl python3

# ─── UFW ───────────────────────────────────────────────────
log "Настраиваю файрвол..."
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow ssh
ufw allow 443/tcp
ufw --force enable

# ─── XRAY ──────────────────────────────────────────────────
log "Устанавливаю Xray..."
bash -c "$(curl -sL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

# ─── ГЕНЕРАЦИЯ КЛЮЧЕЙ И UUID ───────────────────────────────
log "Генерирую REALITY keypair..."
REALITY_KEYS=$(xray x25519)
REALITY_PRIVATE_KEY=$(echo "$REALITY_KEYS" | grep "Private key:" | awk '{print $3}')
REALITY_PUBLIC_KEY=$(echo "$REALITY_KEYS"  | grep "Public key:"  | awk '{print $3}')

log "Генерирую shortId..."
SHORT_ID=$(openssl rand -hex 8)

gen_uuid() { xray uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid; }
[ -z "$UUID_USER1" ] && UUID_USER1=$(gen_uuid)
[ -z "$UUID_USER2" ] && UUID_USER2=$(gen_uuid)
[ -z "$UUID_USER3" ] && UUID_USER3=$(gen_uuid)
[ -z "$UUID_USER4" ] && UUID_USER4=$(gen_uuid)
[ -z "$UUID_USER5" ] && UUID_USER5=$(gen_uuid)
[ -z "$UUID_TUNNEL" ] && UUID_TUNNEL=$(gen_uuid)

# ─── XRAY КОНФИГ ───────────────────────────────────────────
log "Создаю конфиг Xray с REALITY..."
cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": {
    "loglevel": "warning",
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log"
  },
  "inbounds": [
    {
      "port": 443,
      "listen": "0.0.0.0",
      "protocol": "vless",
      "settings": {
        "clients": [
          { "id": "$UUID_USER1", "flow": "xtls-rprx-vision", "comment": "user1" },
          { "id": "$UUID_USER2", "flow": "xtls-rprx-vision", "comment": "user2" },
          { "id": "$UUID_USER3", "flow": "xtls-rprx-vision", "comment": "user3" },
          { "id": "$UUID_USER4", "flow": "xtls-rprx-vision", "comment": "user4" },
          { "id": "$UUID_USER5", "flow": "xtls-rprx-vision", "comment": "user5" }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "$REALITY_DEST",
          "xver": 0,
          "serverNames": [ "$REALITY_SNI" ],
          "privateKey": "$REALITY_PRIVATE_KEY",
          "shortIds": [ "$SHORT_ID", "" ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    }
  ],
  "outbounds": [
    {
      "tag": "to-server2",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "$SERVER2_IP",
            "port": $SERVER2_PORT,
            "users": [
              { "id": "$UUID_TUNNEL", "encryption": "none" }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "none"
      }
    },
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block",  "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "type": "field", "ip": ["geoip:private"], "outboundTag": "block" },
      { "type": "field", "outboundTag": "to-server2", "network": "tcp,udp" }
    ]
  }
}
EOF

mkdir -p /var/log/xray
systemctl enable xray
systemctl restart xray
sleep 2

# ─── ПРОВЕРКА ──────────────────────────────────────────────
log "Проверяю что Xray слушает порт 443..."
if ss -tlnp | grep -q ':443'; then
  echo -e "  Порт 443: ${GREEN}OK ✓${NC}"
else
  warn "Порт 443 не слушается! Проверь: journalctl -u xray -n 50"
fi

log "Проверяю связь с $REALITY_SNI (нужна для REALITY)..."
if curl -s --max-time 5 "https://$REALITY_SNI" -o /dev/null; then
  echo -e "  Связь с $REALITY_SNI: ${GREEN}OK ✓${NC}"
else
  warn "Нет связи с $REALITY_SNI — убедись что сервер имеет доступ в интернет"
fi

# ─── КЛИЕНТСКИЕ КОНФИГИ ────────────────────────────────────
log "Генерирую клиентские конфиги..."
MY_IP=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')
mkdir -p /root/client-configs

for i in 1 2 3 4 5; do
  varname="UUID_USER${i}"
  USER_UUID="${!varname}"

  cat > "/root/client-configs/user${i}_config.json" <<CLIENTEOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "port": 1080,
      "listen": "127.0.0.1",
      "protocol": "socks",
      "settings": { "udp": true }
    },
    {
      "port": 8118,
      "listen": "127.0.0.1",
      "protocol": "http"
    }
  ],
  "outbounds": [
    {
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "$MY_IP",
            "port": 443,
            "users": [
              {
                "id": "$USER_UUID",
                "flow": "xtls-rprx-vision",
                "encryption": "none"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "fingerprint": "chrome",
          "serverName": "$REALITY_SNI",
          "publicKey": "$REALITY_PUBLIC_KEY",
          "shortId": "$SHORT_ID",
          "spiderX": "/"
        }
      }
    }
  ]
}
CLIENTEOF

done

# ─── VLESS ССЫЛКИ ──────────────────────────────────────────
VLESS_FILE="/root/client-configs/vless_links.txt"
echo "# VLESS ссылки — каждая для отдельного пользователя" > "$VLESS_FILE"
echo "# Импортируй в v2rayNG (Android), v2rayN (Windows), Streisand (iOS)" >> "$VLESS_FILE"
echo "" >> "$VLESS_FILE"

for i in 1 2 3 4 5; do
  varname="UUID_USER${i}"
  USER_UUID="${!varname}"
  LINK="vless://${USER_UUID}@${MY_IP}:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&headerType=none#user${i}"
  echo "user${i}: $LINK" >> "$VLESS_FILE"
done

# ─── ИТОГОВЫЙ ВЫВОД ────────────────────────────────────────
echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║      SERVER 1 УСТАНОВЛЕН УСПЕШНО (REALITY mode)     ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "${CYAN}━━━ Параметры сервера ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "  IP сервера:     ${YELLOW}$MY_IP${NC}"
echo -e "  Порт:           ${YELLOW}443${NC}"
echo -e "  Маскировка:     ${YELLOW}$REALITY_SNI${NC} (настоящий сертификат Яндекса)"
echo -e "  Public Key:     ${YELLOW}$REALITY_PUBLIC_KEY${NC}"
echo -e "  Short ID:       ${YELLOW}$SHORT_ID${NC}"
echo ""
echo -e "${CYAN}━━━ Скопируй в server2_install.sh ━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "  SERVER1_IP=${YELLOW}$MY_IP${NC}"
echo -e "  UUID_TUNNEL=${YELLOW}$UUID_TUNNEL${NC}"
echo ""
echo -e "${CYAN}━━━ UUID пользователей ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
for i in 1 2 3 4 5; do
  varname="UUID_USER${i}"
  echo -e "  user${i}: ${GREEN}${!varname}${NC}"
done
echo ""
echo -e "${CYAN}━━━ VLESS ссылки для клиентов ━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
cat "$VLESS_FILE" | grep "^user"
echo ""
echo -e "  Файлы конфигов: ${YELLOW}/root/client-configs/${NC}"
echo ""
echo -e "${GREEN}Статус:${NC}"
systemctl is-active --quiet xray \
  && echo -e "  xray: ${GREEN}running ✓${NC}" \
  || echo -e "  xray: ${RED}FAILED ✗${NC}"
echo ""
echo -e "${YELLOW}Следующий шаг → запусти server2_install.sh на втором сервере${NC}"
