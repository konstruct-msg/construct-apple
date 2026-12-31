#!/bin/bash
# build_crypto_lib.sh
# Собирает Rust-библиотеку construct-core для iOS и Mac Catalyst,
# мёрджит VEIL-символы и копирует .a файлы в корень проекта.
#
# ИСПОЛЬЗОВАНИЕ:
#   ./build_crypto_lib.sh          # iOS + Catalyst (по умолчанию)
#   ./build_crypto_lib.sh --ios    # только iOS device
#   ./build_crypto_lib.sh --cat    # только Mac Catalyst
#   ./build_crypto_lib.sh --clean  # cargo clean перед сборкой

set -e
set -o pipefail

# ── Цвета ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'

ok()   { echo -e "${GREEN}✅${NC} $1"; }
fail() { echo -e "${RED}❌ $1${NC}"; exit 1; }
info() { echo -e "${BLUE}▸${NC} $1"; }
warn() { echo -e "${YELLOW}⚠️${NC}  $1"; }
hdr()  { echo -e "\n${BOLD}━━━  $1  ━━━${NC}"; }

# ── Пути ─────────────────────────────────────────────────────────────────────
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# CONSTRUCT_CORE_PATH: another checkout (a git worktree of construct-core) to build from.
CORE_PATH="${CONSTRUCT_CORE_PATH:-$HOME/Code/construct-core}"

[ -d "$CORE_PATH" ] || \
  CORE_PATH="$PROJECT_ROOT/../construct-core"
[ -d "$CORE_PATH" ] || \
  fail "construct-core не найден. Ожидается ~/Code/construct-core или ../construct-core"

FEATURES="ios,post-quantum"
BUILD_DIR="release"
CARGO_FLAGS="--release"

# ── Аргументы ────────────────────────────────────────────────────────────────
# Build-target flags accumulate (multiple may be combined in one invocation).
# When no build-target flag is passed, the default is iOS device only.
BUILD_IOS=false
BUILD_MAC=false
BUILD_SIM=false
BUILD_DIST=false
DO_CLEAN=false
ANY_TARGET_FLAG=false

for arg in "$@"; do
  case "$arg" in
    --ios)   BUILD_IOS=true;  ANY_TARGET_FLAG=true ;;
    --mac)   BUILD_MAC=true;  ANY_TARGET_FLAG=true ;;
    --sim)   BUILD_SIM=true;  ANY_TARGET_FLAG=true ;;
    --dist)  BUILD_DIST=true; BUILD_MAC=true; ANY_TARGET_FLAG=true ;;  # dist implies mac (adds x86_64)
    --all)   BUILD_IOS=true;  BUILD_MAC=true; BUILD_SIM=true; ANY_TARGET_FLAG=true ;;
    --clean) DO_CLEAN=true ;;
    --debug) BUILD_DIR="debug"; CARGO_FLAGS="" ;;
    -h|--help)
      echo "Использование: $0 [--ios] [--mac] [--sim] [--all] [--dist] [--clean] [--debug]"
      echo "  (без флагов)  iOS device (по умолчанию)"
      echo "  --ios         iOS device (aarch64-apple-ios)"
      echo "  --sim         iOS Симулятор (aarch64-apple-ios-sim + x86_64 fat)"
      echo "  --mac         Нативный macOS arm64 → libconstruct_core_mac.a"
      echo "  --all         Все три таргета (--ios --sim --mac) одним запуском"
      echo "  --dist        Universal macOS fat binary (arm64 + x86_64) для DMG/дистрибуции"
      echo ""
      echo "Флаги таргетов комбинируются: $0 --ios --sim соберёт iOS + Симулятор."
      exit 0 ;;
    *) warn "Неизвестный аргумент: $arg" ;;
  esac
done

# Default to iOS-only when no target flag was passed.
if ! $ANY_TARGET_FLAG; then
  BUILD_IOS=true
fi

# ── Какое ядро собирать ──────────────────────────────────────────────────────
# construct-core.lock names the core whose Swift bindings are committed here. A core of another
# version has another exported API: the app it builds compiles, links, and dies at launch on
# UniFFI's checksum check. So the clone's version must be the lock's, before ten minutes of cargo.
# CONSTRUCT_CORE_UNPINNED=1 builds anyway — for work against an unreleased core, whose bindings
# then come from ./generate_swift_bindings.sh and cannot merge until that core is published.
hdr "Ядро по construct-core.lock"
LOCKED=$(grep -m1 '^CONSTRUCT_CORE_VERSION=' "$PROJECT_ROOT/construct-core.lock" 2>/dev/null | cut -d= -f2)
[ -n "$LOCKED" ] || fail "construct-core.lock не найден: scripts/check_core_pin.py fetch <stamp>"
LOCKED_VERSION="${LOCKED%%+*}"
LOCKED_SHA="${LOCKED##*+}"
CORE_VERSION=$(sed -n 's/^version *= *"\(.*\)"/\1/p' "$CORE_PATH/Cargo.toml" | head -1)
CORE_SHA=$(git -C "$CORE_PATH" rev-parse --short=12 HEAD 2>/dev/null || echo "?")
if [ "$CORE_VERSION" != "$LOCKED_VERSION" ]; then
  if [ "${CONSTRUCT_CORE_UNPINNED:-}" = "1" ]; then
    warn "Ядро $CORE_VERSION+$CORE_SHA, lock — $LOCKED (CONSTRUCT_CORE_UNPINNED=1: собираю всё равно)"
  else
    echo -e "${RED}❌ $CORE_PATH — construct-core $CORE_VERSION+$CORE_SHA, а привязки здесь — $LOCKED.${NC}"
    echo "   Приложение с таким xcframework упадёт при запуске (контрольная сумма UniFFI)."
    echo "   Соберите ядро из lock:"
    echo "     git -C $CORE_PATH fetch && git -C $CORE_PATH switch --detach $LOCKED_SHA"
    echo "   или перейдите на новое ядро: scripts/check_core_pin.py latest"
    exit 1
  fi
elif [ "$CORE_SHA" != "$LOCKED_SHA" ]; then
  warn "Ядро $CORE_VERSION+$CORE_SHA, lock — $LOCKED: та же версия, тот же API; для выпуска соберите $LOCKED_SHA"
else
  ok "construct-core $LOCKED"
fi

# ── Проверка зависимостей ─────────────────────────────────────────────────────
hdr "Проверка зависимостей"
command -v cargo   &>/dev/null || fail "cargo не установлен (https://rustup.rs)"
command -v libtool &>/dev/null || fail "libtool не найден (должен быть в Xcode Command Line Tools)"
ok "cargo $(cargo --version | cut -d' ' -f2), libtool найден"

# ── cargo clean (опционально) ─────────────────────────────────────────────────
if $DO_CLEAN; then
  hdr "Cargo clean"
  cd "$CORE_PATH"
  cargo clean
  ok "Кеш очищен"
fi

# Нижняя граница macOS у приложения. Без неё код на C (SQLCipher, ring) собирается под версию
# SDK: 2026-11-25 Intel-срез вышел с объектами «macOS 27.0», а линкер об этом только предупреждает.
MACOS_MIN="15.0"

# ── Функция: сборка одного таргета ───────────────────────────────────────────
build_target() {
  local arch="$1"
  info "Сборка для $arch ($BUILD_DIR)…"
  cd "$CORE_PATH"
  touch src/crypto/handshake/x3dh.rs
  local deploy_env=""
  case "$arch" in
    aarch64-apple-ios)          deploy_env="IPHONEOS_DEPLOYMENT_TARGET=18.0" ;;
    aarch64-apple-ios-sim|x86_64-apple-ios) deploy_env="IPHONEOS_DEPLOYMENT_TARGET=18.0" ;;
    aarch64-apple-darwin|x86_64-apple-darwin) deploy_env="MACOSX_DEPLOYMENT_TARGET=$MACOS_MIN" ;;
  esac
  # Вывод в файл, а не в конвейер с grep. Раньше здесь стояло
  #   cargo build … | grep -E "^error|…" || true
  # и `|| true` был нужен настоящему делу: grep возвращает 1, когда не нашёл ни
  # строки, то есть на чистой сборке. Заодно он проглатывал и провал cargo —
  # `set -o pipefail` выше становился бесполезен, а следующей строкой шло
  # безусловное «✅ Собрано». Ошибка компиляции печаталась и объявлялась успехом;
  # падало потом на «libconstruct_core.a не найден», то есть в другом месте и с
  # другим смыслом.
  #
  # `cargo rustc --crate-type staticlib`, а не `cargo build`: крейт ядра — rlib, staticlib и
  # cdylib сразу, и с тремя типами cargo молча не передаёт LTO из профиля (todo 341). Поэтому
  # ниже проверяется, что флаг дошёл до rustc: `touch` выше гарантирует, что крейт
  # пересобирается и его команда есть в выводе `-v`.
  local log
  log="$(mktemp)"
  if ! env $deploy_env cargo rustc --lib --crate-type staticlib --target "$arch" \
        --features "$FEATURES" $CARGO_FLAGS -v > "$log" 2>&1; then
    grep -E "^error|^error\[" -A 12 "$log" | head -40
    rm -f "$log"
    fail "cargo rustc провалился для $arch — см. вывод выше"
  fi
  grep -E "^warning\[|Compiling construct|Finished" "$log" || true
  if [ "$BUILD_DIR" = "release" ] \
     && ! grep -q -e '--crate-name construct_core .*-C lto=thin' "$log"; then
    rm -f "$log"
    fail "$arch собран без LTO: в команде rustc нет -C lto=thin"
  fi
  rm -f "$log"
  ok "Собрано: $arch"
}

# ── Функция: копирование архива ядра ─────────────────────────────────────────
# VEIL внутри: `lib.rs` ядра реэкспортирует C-символы construct-veil для всех платформ. До
# 2026-11-24 для Apple этого не было, и сюда вклеивался отдельный архив construct-veil. Ядро
# старше этого изменения даст архив без VEIL — он не должен уйти в приложение молча.
install_core() {
  local arch="$1"
  local dest="$2"
  local core_lib="$CORE_PATH/target/$arch/$BUILD_DIR/libconstruct_core.a"

  [ -f "$core_lib" ] || fail "libconstruct_core.a не найден: $core_lib"
  local sym
  for sym in _veil_start _veil_stop _veil_front_ferry_fd; do
    LC_ALL=C grep -qa "$sym" "$core_lib" \
      || fail "$arch: в архиве ядра нет символа $sym — ядро старше реэкспорта VEIL для Apple"
  done
  case "$arch" in
    *-apple-darwin)
      local newer
      newer="$(otool -l "$core_lib" 2>/dev/null \
        | awk -v max="$MACOS_MIN" '/LC_BUILD_VERSION/{b=1} b&&/minos/{b=0; if ($2+0 > max+0) print $2}' \
        | sort -u | tr '\n' ' ')"
      [ -z "$newer" ] || fail "$arch: в архиве ядра объекты для macOS новее $MACOS_MIN: $newer"
      ;;
  esac
  cp "$core_lib" "$dest"

  local size
  size=$(du -sh "$dest" | cut -f1)
  ok "$(basename "$dest")  →  $size"
}

# ── Сборка ────────────────────────────────────────────────────────────────────
hdr "Сборка библиотек"

if $BUILD_MAC; then
  # macOS native uses "mac" feature instead of "ios"
  FEATURES="mac,post-quantum"
fi

$BUILD_IOS && build_target "aarch64-apple-ios"
$BUILD_MAC && build_target "aarch64-apple-darwin"
if $BUILD_DIST; then
  # Intel Mac (Rosetta / distribution universal binary)
  if ! rustup target list --installed 2>/dev/null | grep -q "x86_64-apple-darwin"; then
    info "Добавление цели x86_64-apple-darwin…"
    rustup target add x86_64-apple-darwin
  fi
  build_target "x86_64-apple-darwin"
fi
if $BUILD_SIM; then
  build_target "aarch64-apple-ios-sim"
  # x86_64 simulator needed for generic/platform=iOS Simulator builds on Intel and CI
  if ! rustup target list --installed 2>/dev/null | grep -q "x86_64-apple-ios"; then
    info "Добавление цели x86_64-apple-ios…"
    rustup target add x86_64-apple-ios
  fi
  build_target "x86_64-apple-ios"
fi

# ── Копирование ───────────────────────────────────────────────────────
hdr "Копирование"

$BUILD_IOS && install_core "aarch64-apple-ios"        "$PROJECT_ROOT/libconstruct_core.a"
if $BUILD_DIST; then
  # Universal fat binary: arm64 + x86_64 (for DMG / distribution)
  TMPDIR_DIST="/tmp/construct_mac_dist"
  mkdir -p "$TMPDIR_DIST"
  install_core "aarch64-apple-darwin"  "$TMPDIR_DIST/libconstruct_core_arm64.a"
  install_core "x86_64-apple-darwin"   "$TMPDIR_DIST/libconstruct_core_x86_64.a"
  lipo -create "$TMPDIR_DIST/libconstruct_core_arm64.a" "$TMPDIR_DIST/libconstruct_core_x86_64.a" \
       -output "$PROJECT_ROOT/libconstruct_core_mac.a"
  ok "Universal macOS fat binary (arm64 + x86_64) → libconstruct_core_mac.a"
elif $BUILD_MAC; then
  install_core "aarch64-apple-darwin"  "$PROJECT_ROOT/libconstruct_core_mac.a"
fi
if $BUILD_SIM; then
  # Fat simulator binary: arm64 (Apple Silicon sim) + x86_64 (Intel sim)
  TMPDIR_SIM="/tmp/construct_sim"
  mkdir -p "$TMPDIR_SIM"
  install_core "aarch64-apple-ios-sim" "$TMPDIR_SIM/libconstruct_core_arm64.a"
  install_core "x86_64-apple-ios"      "$TMPDIR_SIM/libconstruct_core_x86_64.a"
  lipo -create "$TMPDIR_SIM/libconstruct_core_arm64.a" "$TMPDIR_SIM/libconstruct_core_x86_64.a" \
       -output "$PROJECT_ROOT/libconstruct_core_sim.a"
  ok "Universal simulator fat binary (arm64 + x86_64) → libconstruct_core_sim.a"
fi

# ── Верификация пролога ───────────────────────────────────────────────────────
hdr "Верификация"
check_prologue() {
  local file="$1"
  local label="$2"
  # grep -a: читать бинарник как текст; -q: тихий режим
  if grep -qa "KonstruktX3DH-v1" "$file" 2>/dev/null; then
    ok "$label: пролог KonstruktX3DH-v1 ✓"
  else
    fail "$label: строка KonstruktX3DH-v1 НЕ НАЙДЕНА в бинарнике!"
  fi
}

$BUILD_IOS && check_prologue "$PROJECT_ROOT/libconstruct_core.a"          "iOS"
( $BUILD_MAC || $BUILD_DIST ) && check_prologue "$PROJECT_ROOT/libconstruct_core_mac.a" "macOS"
if $BUILD_SIM; then
  check_prologue "$PROJECT_ROOT/libconstruct_core_sim.a" "Simulator (arm64)"
  ok "Simulator fat binary: $(lipo -info $PROJECT_ROOT/libconstruct_core_sim.a 2>/dev/null | sed 's/.*are: //')"
fi

# ── Обновление ConstructCore.xcframework ─────────────────────────────────────
# Slice paths are read from Info.plist's LibraryIdentifier + LibraryPath. Hard-coded
# here because the xcframework layout is stable; if you change it, also update
# Info.plist + delete/recreate the slice folder. The cp calls deliberately run
# without `&&` so set -e + pipefail surface any failure instead of silently dropping.
XCFW="$PROJECT_ROOT/ConstructCore.xcframework"
if [ -d "$XCFW" ]; then
  hdr "Обновление xcframework"
  if $BUILD_IOS; then
    cp "$PROJECT_ROOT/libconstruct_core.a"     "$XCFW/ios-arm64/libconstruct_core.a"
    ok "ios-arm64 → xcframework"
  fi
  if $BUILD_MAC || $BUILD_DIST; then
    cp "$PROJECT_ROOT/libconstruct_core_mac.a" "$XCFW/macos-arm64/libconstruct_core_mac.a"
    ok "macos-arm64 → xcframework"
  fi
  if $BUILD_SIM; then
    cp "$PROJECT_ROOT/libconstruct_core_sim.a" "$XCFW/ios-arm64_x86_64-simulator/libconstruct_core_sim.a"
    ok "ios-arm64_x86_64-simulator → xcframework (arm64 + x86_64 fat)"
  fi
fi

# ── Какое ядро лежит в каждом срезе ──────────────────────────────────────────
# The .a files are not in git, so nothing in this repo records which
# construct-core a working copy links against. `git log` in the sibling repo
# answers a different question — what is checked out now, not what was built —
# and today that answer was wrong for a whole session.
#
# The disagreement check is the point. AGENTS.md warns that a narrowed rebuild
# (`--ios` without `--mac`) leaves the other slice from an older core, that
# nothing on the iOS side notices, and that Desktop then fails to link against
# an xcframework that looks perfectly well-formed. With a stamp per slice that
# state is one line of output instead of a linker error a day later.
if [ -d "$XCFW" ]; then
  hdr "Ядро в срезах"
  stamps=""
  for slice in ios-arm64/libconstruct_core.a \
               macos-arm64/libconstruct_core_mac.a \
               ios-arm64_x86_64-simulator/libconstruct_core_sim.a; do
    [ -f "$XCFW/$slice" ] || continue
    stamp=$(strings -a "$XCFW/$slice" | grep -o -m1 'CONSTRUCT_CORE_VERSION=.*' || true)
    if [ -n "$stamp" ]; then
      ok "${slice%%/*}: $stamp"
      stamps="$stamps$stamp\n"
    else
      # Cores older than construct-core 847067f carry no stamp at all.
      warn "${slice%%/*}: без штампа — ядро старше construct-core 847067f"
      stamps="$stamps(без штампа)\n"
    fi
  done
  if [ "$(printf "$stamps" | sort -u | wc -l | tr -d ' ')" != "1" ]; then
    warn "Срезы собраны из разных ядер. Пересоберите с --all."
  fi
  python3 -I "$PROJECT_ROOT/scripts/check_core_pin.py" slices || true
fi
python3 -I "$PROJECT_ROOT/scripts/check_core_pin.py" latest || true

# ── Готово ────────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}Готово! Следующие шаги в Xcode:${NC}"
echo "  1. ⌘⇧K  — Product → Clean Build Folder"
echo "  2. ⌘R   — Build & Run (iPhone через USB или Mac Catalyst)"
echo "  3. Settings → Diagnostics → Reset local data  (очистить Keychain)"
echo ""
