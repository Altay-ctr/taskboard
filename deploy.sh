#!/bin/sh

# ============================================
# deploy.sh — автоматическое развёртывание TaskBoard
# ============================================

set -e

# ---------- Переменные ----------
APP_NAME="taskboard"
APP_DIR="$(cd "$(dirname "$0")" && pwd)"
REPOSITORY_URL="https://github.com/sharton/taskboard.git"
DB_NAME="taskboard"
DB_USER="taskboard"
DB_PASSWORD="taskboard"
APP_PORT="8000"
VENV_DIR=".venv"
DATABASE_URL="postgresql+psycopg://${DB_USER}:${DB_PASSWORD}@localhost:5432/${DB_NAME}"

echo "=== Starting deployment of $APP_NAME ==="
echo "Working directory: $APP_DIR"
cd "$APP_DIR"

# ---------- 1. Установка системных пакетов ----------
echo ""
echo ">>> [1/7] Checking and installing system packages..."

install_package() {
    pkg_name="$1"
    cmd_check="$2"

    if command -v "$cmd_check" >/dev/null 2>&1; then
        echo "  ✓ $pkg_name already installed"
    else
        echo "  → Installing $pkg_name..."
        sudo apt-get update -qq
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg_name"
        echo "  ✓ $pkg_name installed"
    fi
}

install_package "git" "git"
install_package "python3" "python3"
install_package "python3-pip" "pip3"
install_package "python3-venv" "python3"
install_package "curl" "curl"
install_package "postgresql" "psql"
install_package "postgresql-contrib" "psql"

# ---------- 2. Получение исходного кода ----------
echo ""
echo ">>> [2/7] Checking source code..."

if [ ! -f "requirements.txt" ]; then
    echo "  → Cloning repository..."
    git clone "$REPOSITORY_URL" .
else
    echo "  ✓ Source code already present"
fi

# ---------- 3. Виртуальное окружение ----------
echo ""
echo ">>> [3/7] Setting up Python virtual environment..."

if [ ! -d "$VENV_DIR" ]; then
    echo "  → Creating virtual environment..."
    python3 -m venv "$VENV_DIR"
    echo "  ✓ Virtual environment created"
else
    echo "  ✓ Virtual environment already exists"
fi

# shellcheck source=/dev/null
. "$VENV_DIR/bin/activate"

# ---------- 4. Установка Python-зависимостей ----------
echo ""
echo ">>> [4/7] Installing Python dependencies..."

pip install --upgrade pip -q
pip install -r requirements.txt -q
echo "  ✓ Dependencies installed"

# ---------- 5. Подготовка PostgreSQL ----------
echo ""
echo ">>> [5/7] Configuring PostgreSQL..."

echo "  → Starting PostgreSQL service..."
sudo systemctl start postgresql 2>/dev/null || sudo service postgresql start
sudo systemctl enable postgresql 2>/dev/null || true

# Создаём пользователя (если не существует)
USER_EXISTS=$(sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'" 2>/dev/null || echo "0")
if [ "$USER_EXISTS" != "1" ]; then
    echo "  → Creating database user '$DB_USER'..."
    sudo -u postgres psql -c "CREATE USER $DB_USER WITH PASSWORD '$DB_PASSWORD';" >/dev/null
    echo "  ✓ User created"
else
    echo "  ✓ User '$DB_USER' already exists"
fi

# Создаём базу данных (если не существует)
DB_EXISTS=$(sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'" 2>/dev/null || echo "0")
if [ "$DB_EXISTS" != "1" ]; then
    echo "  → Creating database '$DB_NAME'..."
    sudo -u postgres psql -c "CREATE DATABASE $DB_NAME OWNER $DB_USER;" >/dev/null
    echo "  ✓ Database created"
else
    echo "  ✓ Database '$DB_NAME' already exists"
fi

# Выдаём права
sudo -u postgres psql -d "$DB_NAME" -c "GRANT ALL PRIVILEGES ON DATABASE $DB_NAME TO $DB_USER;" >/dev/null 2>&1 || true
sudo -u postgres psql -d "$DB_NAME" -c "GRANT ALL ON SCHEMA public TO $DB_USER;" >/dev/null 2>&1 || true
sudo -u postgres psql -d "$DB_NAME" -c "ALTER DATABASE $DB_NAME OWNER TO $DB_USER;" >/dev/null 2>&1 || true
sudo -u postgres psql -d "$DB_NAME" -c "ALTER SCHEMA public OWNER TO $DB_USER;" >/dev/null 2>&1 || true

echo "  ✓ PostgreSQL configured"

# ---------- 6. Запуск приложения ----------
echo ""
echo ">>> [6/7] Starting application..."

# Останавливаем старый процесс, если он есть
if [ -f /tmp/taskboard.pid ]; then
    OLD_PID=$(cat /tmp/taskboard.pid 2>/dev/null || true)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        echo "  → Stopping previous instance (PID $OLD_PID)..."
        kill "$OLD_PID" 2>/dev/null || true
        sleep 1
    fi
fi

# Убиваем процесс, если порт занят
if command -v fuser >/dev/null 2>&1; then
    fuser -k "${APP_PORT}/tcp" 2>/dev/null || true
elif command -v lsof >/dev/null 2>&1; then
    lsof -ti:"$APP_PORT" | xargs -r kill -9 2>/dev/null || true
fi

export DATABASE_URL
export APP_NAME="TaskBoard"

echo "  → Starting uvicorn on port $APP_PORT..."
"$VENV_DIR/bin/uvicorn" app.main:app --host 0.0.0.0 --port "$APP_PORT" > /tmp/taskboard.log 2>&1 &
APP_PID=$!
echo "$APP_PID" > /tmp/taskboard.pid

# ---------- 7. Проверка healthcheck ----------
echo ""
echo ">>> [7/7] Checking application health..."

MAX_RETRIES=15
RETRY=0
SUCCESS=0

while [ $RETRY -lt $MAX_RETRIES ]; do
    if curl -sf "http://localhost:${APP_PORT}/api/health" > /dev/null 2>&1; then
        SUCCESS=1
        break
    fi
    RETRY=$((RETRY + 1))
    echo "  → Waiting for application... ($RETRY/$MAX_RETRIES)"
    sleep 1
done

if [ $SUCCESS -eq 1 ]; then
    echo ""
    echo "============================================"
    echo "  Application deployed successfully."
    echo "  Application is available at: http://localhost:${APP_PORT}"
    echo "  Swagger UI:                  http://localhost:${APP_PORT}/docs"
    echo "  Healthcheck:                 http://localhost:${APP_PORT}/api/health"
    echo "============================================"
    exit 0
else
    echo ""
    echo "ERROR: Application failed to start within timeout."
    echo "Last 30 lines of log:"
    tail -n 30 /tmp/taskboard.log 2>/dev/null || echo "(no log available)"
    exit 1
fi
