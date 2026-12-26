#!/usr/bin/env bash
#
# Раскладка всех базовых артефактов и обновление Resources/components.lock.json.
#
# Использование:
#   Scripts/vendor-all.sh
#
# Отдельные этапы можно запускать по одному; см. скрипты в этом каталоге.
# Скрипт идемпотентен: повторный запуск переиспользует скачанные кэши и
# расложенные деревья и создаёт идентичный файл блокировки.

set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Готовые .NET-сервисы и общий инструмент ffmpeg.
"$SCRIPTS_DIR/fetch-dotnet-components.sh"
"$SCRIPTS_DIR/fetch-ffmpeg.sh"

# Общие рантаймы.
"$SCRIPTS_DIR/fetch-python-runtime.sh"
"$SCRIPTS_DIR/fetch-node-runtime.sh"

# Компоненты, собираемые из исходников или собираемые из wheel'ов.
"$SCRIPTS_DIR/build-bazarr.sh"
"$SCRIPTS_DIR/build-solver.sh"
"$SCRIPTS_DIR/build-seerr.sh"
"$SCRIPTS_DIR/build-transmission.sh"

"$SCRIPTS_DIR/generate-notice.sh"
"$SCRIPTS_DIR/verify-vendor.sh"

printf '\nBaseline staged in %s\n' "${MS_VENDOR_DIR:-$(cd "$SCRIPTS_DIR/.." && pwd)/Vendor}"
