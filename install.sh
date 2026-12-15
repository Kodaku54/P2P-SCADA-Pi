#!/bin/bash
# install.sh: підготовка Raspberry Pi до роботи шлюзу P2P-SCADA.
#
# Що робить скрипт:
#   1. встановлює Tailscale (якщо його ще немає);
#   2. підключає Pi до мережі Tailscale з тегом tag:gateway (вхід через браузер);
#   3. створює віртуальне середовище Python і ставить залежності;
#   4. створює порожній sensors.json, якщо його немає;
#   5. створює і запускає службу systemd, щоб шлюз стартував сам після перезавантаження.
#
# Запуск (з папки з кодом шлюзу, від звичайного користувача, не від root):
#   bash install.sh

# Зупинитися одразу, якщо будь-яка команда завершилась помилкою.
# Без цього скрипт мовчки пішов би далі після збою.
set -e

# Папка, в якій лежить цей скрипт. Далі працюємо саме в ній.
# $(...) виконує команду і підставляє її вивід; "$0" це шлях до самого скрипта.
APP_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$APP_DIR"

SERVICE_NAME="p2p-scada-gateway"
GATEWAY_TAG="tag:gateway"

# --- Перевірка: скрипт не можна запускати від root --------------------------
# Інакше віртуальне середовище й файли даних належатимуть root,
# а служба працюватиме від звичайного користувача і не зможе в них писати.
# id -u повертає числовий ідентифікатор користувача; для root він дорівнює 0.
if [ "$(id -u)" -eq 0 ]; then
    echo "Запустіть скрипт від звичайного користувача: bash install.sh (без sudo)."
    exit 1
fi

# --- Параметри Modbus-пристрою ----------------------------------------------
# read -p виводить підказку й чекає введення. ${VAR:-значення} підставляє
# значення за замовчуванням, якщо користувач просто натиснув Enter.
echo
echo "Параметри Modbus-пристрою (Enter залишає значення за замовчуванням)."
read -p "Адреса Modbus-пристрою [127.0.0.1]: " MODBUS_HOST
read -p "Порт Modbus-пристрою [10502]: " MODBUS_PORT
MODBUS_HOST="${MODBUS_HOST:-127.0.0.1}"
MODBUS_PORT="${MODBUS_PORT:-10502}"

# --- 1. Tailscale -----------------------------------------------------------
echo
echo "[1/5] Tailscale"

# command -v перевіряє, чи є така команда в системі.
# Коли команди немає, умова з "!" спрацьовує і ми встановлюємо Tailscale.
if ! command -v tailscale > /dev/null 2>&1; then
    echo "Встановлюю Tailscale..."
    # Офіційний скрипт Tailscale сам визначає версію ОС і додає потрібний репозиторій.
    # Спочатку зберігаємо його у файл, потім запускаємо: так видно помилку завантаження.
    curl -fsSL https://tailscale.com/install.sh -o /tmp/tailscale-install.sh
    sudo sh /tmp/tailscale-install.sh
else
    echo "Tailscale вже встановлено."
fi

# --- 2. Підключення до мережі -----------------------------------------------
echo
echo "[2/5] Підключення до мережі Tailscale"

# "tailscale ip -4" друкує IPv4-адресу вузла, лише якщо він підключений.
# Вивід прибираємо (> /dev/null), нас цікавить тільки результат: вдалося чи ні.
if tailscale ip -4 > /dev/null 2>&1; then
    echo "Вузол уже підключено, пропускаю."
else
    echo "Відкрийте посилання з виводу нижче у браузері й підтвердіть вхід."
    # Тег потрібен, щоб політика доступу пускала до шлюзу лише оператора.
    # Для цього тег tag:gateway має бути описаний у політиці (tagOwners).
    sudo tailscale up --advertise-tags="$GATEWAY_TAG"
fi

# --- 3. Python і залежності -------------------------------------------------
echo
echo "[3/5] Віртуальне середовище Python і залежності"

# python3-venv потрібен для створення віртуального середовища.
sudo apt-get install -y python3-venv

# Якщо папки .venv ще немає (-d перевіряє наявність папки), створюємо її.
if [ ! -d ".venv" ]; then
    python3 -m venv .venv
fi

# Викликаємо pip саме з віртуального середовища, тож пакети не потрапляють у систему.
.venv/bin/pip install -r requirements.txt

# --- 4. sensors.json --------------------------------------------------------
echo
echo "[4/5] Файл sensors.json"

# -f перевіряє наявність файла. Порожній перелік датчиків застосунок
# потім заповнить сам запитом PUT /config.
if [ ! -f "sensors.json" ]; then
    echo '{"Sensors": [], "UpdateRateMs": 500}' > sensors.json
    echo "Створено порожній sensors.json."
else
    echo "sensors.json уже існує, не чіпаю."
fi

# --- 5. Служба systemd ------------------------------------------------------
echo
echo "[5/5] Служба $SERVICE_NAME"

# Вміст файла служби записуємо через "here-document": усе між <<EOF і EOF
# подається на вхід команді tee. Змінні ($USER, $APP_DIR...) підставляються.
# sudo tee потрібен, бо звичайний користувач не може писати в /etc/systemd.
sudo tee "/etc/systemd/system/$SERVICE_NAME.service" > /dev/null <<EOF
[Unit]
Description=P2P-SCADA gateway
# Запускати після того, як з'явилась мережа.
After=network-online.target
Wants=network-online.target

[Service]
User=$USER
WorkingDirectory=$APP_DIR
ExecStart=$APP_DIR/.venv/bin/python gateway.py --host $MODBUS_HOST --port $MODBUS_PORT
# Якщо шлюз упав, systemd перезапустить його через 5 секунд.
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# Перечитуємо конфігурацію systemd, вмикаємо автозапуск і запускаємо службу.
# restart (а не start) потрібен, щоб при повторному запуску скрипта
# служба підхопила нові параметри.
sudo systemctl daemon-reload
sudo systemctl enable "$SERVICE_NAME"
sudo systemctl restart "$SERVICE_NAME"

# --- Перевірка --------------------------------------------------------------
echo
echo "Чекаю запуску шлюзу..."
sleep 3

if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo "Шлюз працює."
    # Відповідь /health показує ідентифікатор шлюзу й стан зв'язку з Modbus.
    curl -s http://127.0.0.1:8765/health || true
    echo
    echo "Адреса в Tailscale: $(tailscale ip -4)"
    echo "Журнал шлюзу: journalctl -u $SERVICE_NAME -f"
else
    echo "Служба не запустилась. Дивіться: journalctl -u $SERVICE_NAME -n 30"
    exit 1
fi
