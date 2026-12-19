#!/usr/bin/env bash
set -euo pipefail

# Подгружаем локальный .env, если он есть (в GitHub Actions переменные придут из Secrets)
if [ -f ".env" ]; then
    set -a
    source .env
    set +a
fi

# Используем sqlfluff из локального venv, а в CI — из глобального PATH
if [ -x "./venv/bin/sqlfluff" ]; then
    ./venv/bin/sqlfluff lint "$@"
else
    sqlfluff lint "$@"
fi
