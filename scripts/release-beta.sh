#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

fail() {
    printf 'Ошибка beta-сборки: %s\n' "$*" >&2
    exit 1
}

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist) ||
    fail 'не удалось прочитать версию из Resources/Info.plist.'
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail "некорректная версия: $VERSION"

DMG_NAME="aer-$VERSION.dmg"
mkdir -p .build dist
if [[ -f "dist/$DMG_NAME" ]]; then
    ARCHIVE=".build/beta-archive/$(date +%Y%m%d-%H%M%S)"
    mkdir -p .build/beta-archive
    mkdir "$ARCHIVE" || fail "не удалось создать архив $ARCHIVE."
    for file in "$DMG_NAME" "$DMG_NAME.sha256" README-beta.txt; do
        if [[ -f "dist/$file" ]]; then
            cp -p "dist/$file" "$ARCHIVE/"
        fi
    done
    printf 'Архив предыдущего DMG: %s/%s\n' "$PWD" "$ARCHIVE"
fi

bash scripts/build.sh || fail 'scripts/build.sh завершился с ошибкой.'
[[ -x build/aer.app/Contents/MacOS/aer ]] || fail 'в build/aer.app нет исполняемого файла aer.'

WORK=$(mktemp -d "$PWD/.build/beta-release.XXXXXXXX")
STAGE="$WORK/stage"
MNT="$WORK/mount"
DMG="$WORK/dist/$DMG_NAME"

cleanup() {
    local status=$?
    if [[ -d "$MNT" ]] && ! rmdir "$MNT" 2>/dev/null; then
        if ! hdiutil detach "$MNT"; then
            printf 'Не удалось отключить образ. Временная папка сохранена: %s\n' "$WORK" >&2
            exit 1
        fi
    fi
    if ! rm -rf "$WORK"; then
        printf 'Не удалось удалить временную папку: %s\n' "$WORK" >&2
        exit 1
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$STAGE" "$MNT" "$WORK/dist"
ditto build/aer.app "$STAGE/aer.app"
ln -s /Applications "$STAGE/Applications"

# aer.app содержит один исполняемый файл. Вложенных компонентов для подписи нет.
codesign --force --sign - "$STAGE/aer.app" || fail 'codesign не смог подготовить aer.app с ad-hoc.'
codesign --verify --strict "$STAGE/aer.app" || fail 'codesign не подтвердил целостность aer.app.'

hdiutil create -volname aer -srcfolder "$STAGE" -ov -format UDZO "$DMG" ||
    fail 'hdiutil не смог создать DMG.'
(
    cd "$WORK/dist"
    shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256"
)
sed "s/@VERSION@/$VERSION/g" scripts/README-beta.txt > "$WORK/dist/README-beta.txt"

hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$DMG" ||
    fail 'hdiutil не смог смонтировать DMG только для чтения.'
[[ -x "$MNT/aer.app/Contents/MacOS/aer" ]] || fail 'в DMG нет исполняемого файла aer.'
[[ -L "$MNT/Applications" && "$(readlink "$MNT/Applications")" == /Applications ]] ||
    fail 'в DMG нет ссылки Applications → /Applications.'
codesign --verify --strict "$MNT/aer.app" || fail 'codesign не подтвердил целостность приложения в DMG.'
(
    cd "$WORK/dist"
    shasum -a 256 -c "$DMG_NAME.sha256"
) || fail 'контрольная сумма DMG не совпала.'
hdiutil detach "$MNT" || fail 'hdiutil не смог отключить DMG.'

mv -f "$DMG" "$DMG.sha256" "$WORK/dist/README-beta.txt" dist/
printf 'DMG: %s/dist/%s\n' "$PWD" "$DMG_NAME"
printf 'Размер: %s байт\n' "$(stat -f%z "dist/$DMG_NAME")"
read -r SHA256 _ < "dist/$DMG_NAME.sha256"
printf 'SHA-256: %s\n' "$SHA256"
