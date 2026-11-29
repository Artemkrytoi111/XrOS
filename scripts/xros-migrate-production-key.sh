#!/bin/bash
# XrOS — Атомарная миграция production GPG-ключа (шаблон, НЕ выполнять без отдельного разрешения владельца).
#
# Назначение: безопасно заменить 7 production-подписей, публичный ключ и
# fingerprint со старого ключа (B16629E8…) на новый (6581D371…).
# Новый ключ бессрочный: offline master + отдельный online signing subkey.
#
# Принципы (Фаза 4.5 §2, Фаза 5D):
#   - set -e НЕ является атомарной транзакцией. Используются отдельные
#     candidate directories, staging, полная проверка ДО замены, журнал,
#     backup и автоматический rollback при сбое.
#   - Не допускается состояние со смешанными старыми и новыми подписями.
#   - Не допускается частично обновлённый ключ/FPR.
#
# Требования перед запуском (все — отдельные разрешения владельца):
#   1. Публикация переходного пакета xros-keyring и исправленных aliases.
#   2. Период внедрения (рекомендуется не менее 4 недель).
#   3. Решение владельца о переключении подписей.
#   4. Наличие 7 новых БИНАРНЫХ (dearmored) .sig от нового ключа
#      (armored .sig от Carolyn НЕ подходят для pacman — см. Фазу 5 §6).
#   5. Наличие нового публичного ключа (offline master и online subkey проверены локально).
#
# Использование (только после разрешения):
#   sudo bash scripts/xros-migrate-production-key.sh \
#       --new-sigs-dir /path/to/new-sigs-binary \
#       --new-public-key /path/to/xros-public-new.key
#
# Скрипт НЕ создаёт ISO, НЕ делает commit/push, НЕ публикует релиз,
# НЕ отзывает старый ключ, НЕ удаляет старый приватный ключ.
# Отзыв старого ключа — отдельный этап после успешной миграции.

set -u -o pipefail

OLD_FPR="B16629E8B17270764AED33013D1718A6EE45C94C"
NEW_FPR="6581D371F57842A8AE1DED4D5FF560A5652F1A98"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="${REPO_ROOT}/repo/xros/os/x86_64"
SNAP_DIR="${REPO_ROOT}/profile/airootfs/usr/share/xros/repo/xros/os/x86_64"
NEW_SIGS_DIR=""
NEW_PUBKEY=""

# Семь файлов, подписи которых заменяются.
ARTIFACTS=(
  "xros-branding-1.0-2-any.pkg.tar.zst"
  "xros-cli-1.0-2-x86_64.pkg.tar.zst"
  "xros-installer-1.0-6-x86_64.pkg.tar.zst"
  "xros-welcome-1.0-3-any.pkg.tar.zst"
  "xros.db.tar.gz"
  "xros.files.tar.gz"
  "xros-sources.manifest"
)

# Одно место, где хранится fingerprint как значение: xros-gpg.conf.
# В обоих pacman.conf FPR есть только внутри комментария A-04 (он уже
# называет новый ключ) — sed по OLD_FPR там no-op, поэтому из списка
# они убраны (P1-14).
FPR_FILES=(
  "${REPO_ROOT}/profile/airootfs/usr/share/xros/xros-gpg.conf"
)

# Три места, где хранится публичный ключ.
PUBKEY_FILES=(
  "${REPO_ROOT}/xros-gpg-prod/xros-public.key"
  "${REPO_ROOT}/profile/airootfs/usr/share/xros/xros-public.key"
)

log()  { echo "[$(date -Is)] $*"; }
fail() { echo "[$(date -Is)] ОШИБКА: $*" >&2; exit 1; }

usage() {
  echo "Использование: $0 --new-sigs-dir DIR --new-public-key FILE"
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --new-sigs-dir)     NEW_SIGS_DIR="$2"; shift 2 ;;
    --new-public-key)   NEW_PUBKEY="$2"; shift 2 ;;
    *) usage ;;
  esac
done

[[ -n "$NEW_SIGS_DIR" && -d "$NEW_SIGS_DIR" ]] || fail "--new-sigs-dir не задан или не существует"
[[ -n "$NEW_PUBKEY" && -f "$NEW_PUBKEY" ]] || fail "--new-public-key не задан или не существует"

# --- Этап 0: подготовка рабочих каталогов и журнала ---
STAMP="$(date +%Y-%m-%d_%H%M%S)"
WORK="/tmp/xros-migration-${STAMP}"
CANDIDATE="${WORK}/candidate"
BACKUP="${WORK}/backup"
JOURNAL="${WORK}/journal.txt"
mkdir -p "$CANDIDATE" "$BACKUP"
echo "=== Журнал миграции production-ключа XrOS ===" > "$JOURNAL"
echo "Начало: $(date -Is)" >> "$JOURNAL"
echo "Старый FPR: $OLD_FPR" >> "$JOURNAL"
echo "Новый FPR:  $NEW_FPR" >> "$JOURNAL"

# Автоматический откат при любом сбое после начала замены.
ROLLBACK_NEEDED=0
rollback() {
  local rc=$?
  if [[ "$ROLLBACK_NEEDED" == "1" ]]; then
    log "СБОЙ (код $rc) — автоматический откат из бэкапа ${BACKUP}"
    echo "СБОЙ (код $rc) — откат" >> "$JOURNAL"
    local rb_fail=0
    # Восстанавливаем каждый файл на СВОЁ место, а не весь каталог
    # бэкапа целиком: иначе SHA256SUMS и подкаталоги бэкапа (snapshot/,
    # pubkey/, configs/) попадают в репозиторий.
    local f i
    # Подписи артефактов — как публичные ключи ниже: отсутствовавшей
    # на момент бэкапа подписи соответствует маркер .absent, и откат
    # удаляет созданную миграцией подпись, а не восстанавливает её.
    for f in "${ARTIFACTS[@]}"; do
      if [[ -f "${BACKUP}/${f}.sig" ]]; then
        cp -a "${BACKUP}/${f}.sig" "${REPO_DIR}/${f}.sig" || rb_fail=1
      elif [[ -f "${BACKUP}/${f}.absent" ]]; then
        rm -f "${REPO_DIR}/${f}.sig" || rb_fail=1
      else
        rb_fail=1
      fi
      if [[ -f "${BACKUP}/snapshot/${f}.sig" ]]; then
        cp -a "${BACKUP}/snapshot/${f}.sig" "${SNAP_DIR}/${f}.sig" || rb_fail=1
      elif [[ -f "${BACKUP}/snapshot/${f}.absent" ]]; then
        rm -f "${SNAP_DIR}/${f}.sig" || rb_fail=1
      else
        rb_fail=1
      fi
    done
    # Алиасы БД — только если были в бэкапе.
    for f in xros.db.sig xros.files.sig; do
      if [[ -f "${BACKUP}/${f}" ]]; then cp -a "${BACKUP}/${f}" "${REPO_DIR}/${f}" || rb_fail=1; fi
      if [[ -f "${BACKUP}/snapshot/${f}" ]]; then cp -a "${BACKUP}/snapshot/${f}" "${SNAP_DIR}/${f}" || rb_fail=1; fi
    done
    # Публичные ключи — каждый на своё место (по индексу: у обеих копий
    # одно имя файла). Копия, которой не было на момент бэкапа (маркер
    # .absent), удаляется — иначе после отката останется новый ключ.
    for i in "${!PUBKEY_FILES[@]}"; do
      if [[ -f "${BACKUP}/pubkey/${i}-xros-public.key" ]]; then
        cp -a "${BACKUP}/pubkey/${i}-xros-public.key" "${PUBKEY_FILES[$i]}" || rb_fail=1
      elif [[ -f "${BACKUP}/pubkey/${i}.absent" ]]; then
        rm -f "${PUBKEY_FILES[$i]}" || rb_fail=1
      fi
    done
    # Конфиги с FPR — каждый на своё место.
    for i in "${!FPR_FILES[@]}"; do
      if [[ -f "${BACKUP}/configs/${i}-$(basename "${FPR_FILES[$i]}")" ]]; then
        cp -a "${BACKUP}/configs/${i}-$(basename "${FPR_FILES[$i]}")" "${FPR_FILES[$i]}" || rb_fail=1
      fi
    done
    if [[ "$rb_fail" -eq 0 ]]; then
      log "Откат завершён. Проверьте состояние вручную."
    else
      log "ОТКАТ НЕПОЛНЫЙ — часть файлов не восстановлена, проверьте вручную!"
    fi
    echo "Откат завершён: $(date -Is)" >> "$JOURNAL"
  fi
  exit "$rc"
}
trap rollback EXIT

# --- Этап 1: backup (до любых изменений) ---
log "Этап 1: backup старых .sig, публичного ключа и конфигов"
mkdir -p "${BACKUP}/snapshot" "${BACKUP}/pubkey" "${BACKUP}/configs"
# Старой подписи может не быть: пакеты, пересобранные workflow после
# последнего подписания (xros-cli 1.0-2, xros-welcome 1.0-3), никогда
# не подписывались старым ключом. Отсутствие помечаем маркером .absent
# (тот же приём, что для публичного ключа ниже) и не падаем.
for f in "${ARTIFACTS[@]}"; do
  if [[ -f "${REPO_DIR}/${f}.sig" ]]; then
    cp -a "${REPO_DIR}/${f}.sig" "${BACKUP}/" || fail "backup: ${f}.sig (repo)"
  else
    touch "${BACKUP}/${f}.absent"
    log "backup: ${f}.sig отсутствует в репозитории — отмечено маркером .absent"
  fi
  if [[ -f "${SNAP_DIR}/${f}.sig" ]]; then
    cp -a "${SNAP_DIR}/${f}.sig" "${BACKUP}/snapshot/" || fail "backup: ${f}.sig (snapshot)"
  else
    touch "${BACKUP}/snapshot/${f}.absent"
    log "backup: ${f}.sig отсутствует в snapshot — отмечено маркером .absent"
  fi
done
cp -a "${REPO_DIR}/xros.db.sig" "${BACKUP}/" 2>/dev/null || true
cp -a "${REPO_DIR}/xros.files.sig" "${BACKUP}/" 2>/dev/null || true
cp -a "${SNAP_DIR}/xros.db.sig" "${BACKUP}/snapshot/" 2>/dev/null || true
cp -a "${SNAP_DIR}/xros.files.sig" "${BACKUP}/snapshot/" 2>/dev/null || true
# Публичные ключи — бэкап по индексу: у обеих копий одно имя файла
# (xros-public.key), вторая перезаписала бы первую. Копии может не
# быть (airootfs — gitignored артефакт сборки): отсутствие помечаем
# маркером .absent и не падаем — откат удалит созданную копию.
for i in "${!PUBKEY_FILES[@]}"; do
  if [[ -f "${PUBKEY_FILES[$i]}" ]]; then
    cp -a "${PUBKEY_FILES[$i]}" "${BACKUP}/pubkey/${i}-xros-public.key" || fail "backup: ${PUBKEY_FILES[$i]}"
  else
    touch "${BACKUP}/pubkey/${i}.absent"
    log "backup: ${PUBKEY_FILES[$i]} отсутствует — отмечено маркером .absent"
  fi
done
# Конфиги с FPR — тоже по индексу (имена могут совпадать).
for i in "${!FPR_FILES[@]}"; do
  cp -a "${FPR_FILES[$i]}" "${BACKUP}/configs/${i}-$(basename "${FPR_FILES[$i]}")" || fail "backup: нет ${FPR_FILES[$i]}"
done
(
  cd "$BACKUP" || exit
  mapfile -d '' files < <(find . -type f ! -name SHA256SUMS -print0 | sort -z)
  sha256sum "${files[@]}" > SHA256SUMS
)
# Самопроверка — из каталога бэкапа: записи SHA256SUMS относительные
# (./...), из чужого cwd проверка всегда падала бы.
(cd "$BACKUP" && sha256sum -c SHA256SUMS) >/dev/null || fail "backup: проверка SHA256SUMS не прошла"
log "Backup создан: ${BACKUP} (SHA256SUMS OK)"
echo "Backup: ${BACKUP}" >> "$JOURNAL"

# --- Этап 2: staging кандидата (в отдельном каталоге, production не трогается) ---
log "Этап 2: staging кандидата в ${CANDIDATE}"
for f in "${ARTIFACTS[@]}"; do
  [[ -f "${NEW_SIGS_DIR}/${f}.sig" ]] || fail "кандидат: нет ${f}.sig в ${NEW_SIGS_DIR}"
  cp -a "${NEW_SIGS_DIR}/${f}.sig" "${CANDIDATE}/" || fail "staging: ${f}.sig"
  # Подписи должны быть БИНАРНЫМИ (dearmored). Armored .sig pacman отвергает.
  if head -c 27 "${CANDIDATE}/${f}.sig" | grep -q "BEGIN PGP SIGNATURE"; then
    fail "кандидат: ${f}.sig — ASCII-armored, нужны БИНАРНЫЕ (dearmored) подписи"
  fi
done
cp -a "$NEW_PUBKEY" "${CANDIDATE}/xros-public-new.key" || fail "staging: публичный ключ"
log "Кандидат собран: 7 .sig (бинарные) + публичный ключ"
echo "Кандидат: ${CANDIDATE}" >> "$JOURNAL"

# --- Этап 3: гейт верификации кандидата (ДО замены production) ---
log "Этап 3: гейт верификации кандидата"
TMPG="$(mktemp -d)"; chmod 700 "$TMPG"
gpg --batch --homedir "$TMPG" --import "${CANDIDATE}/xros-public-new.key" >/dev/null 2>&1 \
  || fail "гейт: импорт нового публичного ключа не удался"
IMPORTED_FPR="$(gpg --batch --homedir "$TMPG" --show-keys --with-colons "${CANDIDATE}/xros-public-new.key" 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')"
[[ "$IMPORTED_FPR" == "$NEW_FPR" ]] || fail "гейт: FPR импортированного ключа ($IMPORTED_FPR) != $NEW_FPR"
for f in "${ARTIFACTS[@]}"; do
  # Проверка подписи во временном keyring, только новым ключом.
  # VALIDSIG: первое поле — ключ-подписант (subkey), ПОСЛЕДНЕЕ —
  # primary (master). Сверяем master как последнее поле: подходит
  # и подпись subkey, и подпись самим master.
  OUT="$(gpg --batch --homedir "$TMPG" --status-fd 1 --verify "${CANDIDATE}/${f}.sig" "${REPO_DIR}/${f}" 2>/dev/null)"
  echo "$OUT" | grep -q "VALIDSIG.* ${NEW_FPR}$" || fail "гейт: ${f}.sig — нет VALIDSIG новым ключом"
  # Отсутствие подписи старым ключом (тоже по primary: подпись могла
  # быть сделана старым signing subkey).
  echo "$OUT" | grep -q "VALIDSIG.* ${OLD_FPR}$" && fail "гейт: ${f}.sig — подпись СТАРЫМ ключом"
  # SHA-256 артефакта не изменился (сверка с эталоном Фазы 2 —
  # scripts/xros-migrate-artifacts.sha256 в репозитории; при
  # пересборке пакетов эталон обновляется, иначе гейт падает).
  log "  ${f}: VALIDSIG новым ключом OK"
done
(cd "$REPO_DIR" && sha256sum -c "${REPO_ROOT}/scripts/xros-migrate-artifacts.sha256" >/dev/null) \
  || fail "гейт: артефакты не совпадают с эталоном scripts/xros-migrate-artifacts.sha256"
rm -rf "$TMPG"
log "Гейт пройден: 7/7 VALIDSIG новым ключом, 0 старых подписей"
echo "Гейт: 7/7 VALIDSIG новым ключом" >> "$JOURNAL"

# --- Этап 4: замена (единственный шаг, после которого включается rollback) ---
log "Этап 4: замена production-файлов"
ROLLBACK_NEEDED=1
for f in "${ARTIFACTS[@]}"; do
  cp -a "${CANDIDATE}/${f}.sig" "${REPO_DIR}/${f}.sig" || fail "замена: ${f}.sig (repo)"
  cp -a "${CANDIDATE}/${f}.sig" "${SNAP_DIR}/${f}.sig" || fail "замена: ${f}.sig (snapshot)"
  chmod 644 "${REPO_DIR}/${f}.sig" "${SNAP_DIR}/${f}.sig"
done
# Алиасы БД: rebuild-repo-db хранит их как симлинки на .tar.gz.sig
# (mode 120000) — такой алиас уже указывает на новую подпись после
# замены .tar.gz.sig, копировать нечего: cp файла на самого себя
# через симлинк роняет миграцию. Байтовая копия нужна только если
# алиас — не такой симлинк (обычный файл, симлинк elsewhere или нет
# вообще); тогда старый алиас сначала удаляем, чтобы cp не писал
# сквозь чужой симлинк.
for d in "${REPO_DIR}" "${SNAP_DIR}"; do
  for alias in xros.db.sig xros.files.sig; do
    if [[ -L "$d/$alias" && "$(readlink "$d/$alias")" == "${alias%.sig}.tar.gz.sig" ]]; then
      log "замена: $alias в $d — симлинк на новую подпись, пропускаем"
    else
      rm -f "$d/$alias"
      cp -a "$d/${alias%.sig}.tar.gz.sig" "$d/$alias" || fail "замена: $alias ($d)"
      chmod 644 "$d/$alias"
    fi
  done
done
# Публичный ключ (все три копии).
for f in "${PUBKEY_FILES[@]}"; do
  cp -a "${CANDIDATE}/xros-public-new.key" "$f" || fail "замена: публичный ключ $f"
  chmod 644 "$f"
done
# Fingerprint (все три места).
sed -i "s/${OLD_FPR}/${NEW_FPR}/g" "${FPR_FILES[@]}" || fail "замена: fingerprint в конфигах"
log "Замена выполнена"
echo "Замена выполнена: $(date -Is)" >> "$JOURNAL"

# --- Этап 5: пост-гейт (проверка результата; сбой → автоматический откат) ---
log "Этап 5: пост-гейт"
diff -r "${REPO_DIR}" "${SNAP_DIR}" >/dev/null || fail "пост-гейт: репозиторий != snapshot"
# grep по списку файлов вернул бы 0, если совпал ХОТЯ БЫ один, —
# проверяем каждый файл отдельно.
for f in "${FPR_FILES[@]}"; do grep -q "$NEW_FPR" "$f" || fail "пост-гейт: новый FPR не в $f"; done
for f in "${FPR_FILES[@]}"; do grep -q "$OLD_FPR" "$f" && fail "пост-гейт: старый FPR остался в $f"; done
log "Пост-гейт пройден: repo == snapshot, FPR новый везде"
echo "Пост-гейт: PASS" >> "$JOURNAL"

# --- Этап 6: завершение ---
ROLLBACK_NEEDED=0
trap - EXIT
log "Миграция завершена. Дальнейшие проверки (вне скрипта):"
log "  - scripts/verify-repo-signatures.sh"
log "  - scripts/xros-diagnose.sh (ожидается PASS=313 FAIL=0 SKIP=13)"
log "  - pacman -Sy сценарий B + установка пакета новым ключом"
log "  - гейт автообновления (xros_xros_repo_signed)"
log "Журнал: ${JOURNAL}"
log "Backup: ${BACKUP} (НЕ удалять до подтверждения успешной миграции)"
echo "Завершено: $(date -Is)" >> "$JOURNAL"
echo "Backup: ${BACKUP}" >> "$JOURNAL"
