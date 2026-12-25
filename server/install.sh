#!/usr/bin/env bash
# Установка сервера группы «Навигатора» на VPS (Ubuntu / Debian) одной командой:
#   curl -fsSL https://github.com/kuxnik/Navigator/releases/download/server-latest/install.sh | sudo bash
# Со своим доменом:
#   curl -fsSL .../install.sh | sudo bash -s -- nav.example.ru
# Без домена адрес будет вида https://1-2-3-4.sslip.io (бесплатно, сертификат HTTPS выдаётся автоматически).
set -euo pipefail

REPO="kuxnik/Navigator"
BASE="https://github.com/${REPO}/releases/download/server-latest"

if [ "$(id -u)" != "0" ]; then echo "Запустите с sudo"; exit 1; fi

case "$(uname -m)" in
  x86_64|amd64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) echo "Неподдерживаемая архитектура: $(uname -m)"; exit 1 ;;
esac

if command -v apt-get >/dev/null; then
  apt-get update -qq || true
  apt-get install -y -qq curl ca-certificates tar >/dev/null || true
fi

DOMAIN="${1:-}"
if [ -z "$DOMAIN" ]; then
  IP="$(curl -4 -fsS --max-time 10 https://api.ipify.org || curl -4 -fsS --max-time 10 https://ifconfig.me || true)"
  if [ -z "$IP" ]; then echo "Не удалось узнать внешний IP. Запустите: ... | sudo bash -s -- ваш.домен"; exit 1; fi
  DOMAIN="$(echo "$IP" | tr . -).sslip.io"
fi
echo "==> Адрес сервера будет: https://${DOMAIN}"

echo "==> Скачиваю сервер навигатора (${ARCH})"
curl -fsSL "${BASE}/navigator-server-linux-${ARCH}" -o /usr/local/bin/navigator-server.new
chmod +x /usr/local/bin/navigator-server.new
mv /usr/local/bin/navigator-server.new /usr/local/bin/navigator-server

if ! command -v caddy >/dev/null; then
  echo "==> Скачиваю Caddy (HTTPS)"
  if ! curl -fsSL --max-time 300 "https://caddyserver.com/api/download?os=linux&arch=${ARCH}" -o /usr/local/bin/caddy; then
    VER="$(curl -fsSL https://api.github.com/repos/caddyserver/caddy/releases/latest | grep -m1 '"tag_name"' | sed -E 's/.*"v([^"]+)".*/\1/')"
    curl -fsSL "https://github.com/caddyserver/caddy/releases/download/v${VER}/caddy_${VER}_linux_${ARCH}.tar.gz" | tar -xz -C /usr/local/bin caddy
  fi
  chmod +x /usr/local/bin/caddy
fi

id -u navigator >/dev/null 2>&1 || useradd --system --home /var/lib/navigator --shell /usr/sbin/nologin navigator
mkdir -p /var/lib/navigator /etc/caddy /var/lib/caddy
chown -R navigator: /var/lib/navigator

cat > /etc/caddy/Caddyfile <<EOF
${DOMAIN} {
	encode gzip
	reverse_proxy 127.0.0.1:8080
}
EOF

cat > /etc/systemd/system/navigator.service <<'EOF'
[Unit]
Description=Navigator group server
After=network-online.target
Wants=network-online.target

[Service]
User=navigator
ExecStart=/usr/local/bin/navigator-server -addr 127.0.0.1:8080 -data /var/lib/navigator
Restart=always
RestartSec=3
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/navigator-caddy.service <<'EOF'
[Unit]
Description=Caddy HTTPS for Navigator
After=network-online.target
Wants=network-online.target

[Service]
Environment=XDG_DATA_HOME=/var/lib/caddy XDG_CONFIG_HOME=/var/lib/caddy
ExecStart=/usr/local/bin/caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
fi

systemctl daemon-reload
systemctl enable --now navigator.service navigator-caddy.service
systemctl restart navigator.service navigator-caddy.service

echo "==> Жду, пока Caddy получит сертификат HTTPS…"
OK=""
for i in $(seq 1 40); do
  if curl -fsS --max-time 5 "https://${DOMAIN}/api/health" >/dev/null 2>&1; then OK=1; break; fi
  sleep 3
done

echo
if [ -n "$OK" ]; then
  echo "Готово! Сервер работает."
else
  echo "Сервер запущен, но HTTPS пока не отвечает. Проверьте, что в панели VPS открыты порты 80 и 443,"
  echo "и посмотрите журнал: journalctl -u navigator-caddy -n 50"
fi
echo
echo "  Адрес для приложения:  https://${DOMAIN}"
echo "  Карта группы на ПК:    https://${DOMAIN}/?g=КОД_ГРУППЫ"
echo
for i in $(seq 1 10); do [ -s /var/lib/navigator/admin.key ] && break; sleep 1; done
if [ -s /var/lib/navigator/admin.key ]; then
  echo "  Администратор сервера: https://${DOMAIN}/admin.html"
  echo "  Ключ администратора:   $(cat /var/lib/navigator/admin.key)"
  echo "  (ключ не показывайте никому; посмотреть снова: sudo cat /var/lib/navigator/admin.key)"
  echo
fi
echo "Обновить сервер — запустить эту же команду ещё раз."
