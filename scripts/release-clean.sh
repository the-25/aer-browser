#!/bin/bash
set -euo pipefail

fail() {
    printf 'Ошибка релиза: %s\n' "$*" >&2
    exit 1
}

dry_run=false
if [[ "${1:-}" == --dry-run ]]; then
    dry_run=true
    shift
fi
if [[ $# != 1 || "${1:-}" == -* ]]; then
    printf 'Использование: bash scripts/release-clean.sh [--dry-run] <ref>\n' >&2
    exit 2
fi

ref=$1
case "/$ref/" in
    *//*|*/../*|*/./*|*$'\n'*|*$'\r'*) fail "некорректный ref: $ref" ;;
esac
root=$(git rev-parse --show-toplevel) || fail 'запусти команду внутри репозитория aer.'
cd "$root"
status=$(git status --porcelain)
[[ -z "$status" ]] || fail 'сначала закоммить или используй wip-ветку'

commit=$(git rev-parse --verify --end-of-options "$ref^{commit}") || fail "не удалось найти коммит для $ref"
version=$(git show "$commit:Resources/Info.plist" | /usr/bin/plutil -extract CFBundleShortVersionString raw -o - -- -) ||
    fail "не удалось прочитать версию из Resources/Info.plist в $ref"
[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail "некорректная версия: $version"
git cat-file -e "$commit:scripts/release-beta.sh" || fail "в $ref нет scripts/release-beta.sh"

worktree="$root/.build/release-tree/$ref"
artifact_prefix="$root/.build/release-artifacts/$ref"
dmg_name="aer-$version.dmg"

printf 'Ref: %s\nКоммит: %s\nWorktree: %s\nВерсия: %s\n' "$ref" "$commit" "$worktree" "$version"
if "$dry_run"; then
    printf '%s\n' 'Dry-run. Запланированные шаги:' \
        '1. Создать detached worktree на указанном коммите.' \
        '2. Запустить внутри него bash scripts/release-beta.sh.' \
        "3. Сохранить $dmg_name, SHA-256 и README в $artifact_prefix.<суффикс>." \
        '4. Запросить подтверждение удаления worktree.'
    exit 0
fi

[[ ! -e "$worktree" && ! -L "$worktree" ]] || fail "путь уже существует: $worktree"
git check-ignore -q "$worktree" || fail "путь worktree должен быть игнорируемым Git: $worktree"
mkdir -p "$(dirname "$worktree")"

report_failure() {
    local result=$?
    if [[ "$result" != 0 && -d "$worktree" ]]; then
        printf 'Worktree сохранён: %s\nЛог сборки: %s/.build/release-clean.log\n' "$worktree" "$worktree" >&2
    fi
}
trap report_failure EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

git worktree add --detach "$worktree" "$commit"
(
    cd "$worktree"
    mkdir -p .build
    # The installed Rust toolchain is a build tool, outside the checked-out inputs.
    if [[ -x "$root/.toolchains/cargo/bin/cargo" ]]; then
        export RUSTUP_HOME="$root/.toolchains/rustup"
        export CARGO_HOME="$root/.toolchains/cargo"
        export PATH="$CARGO_HOME/bin:$PATH"
    fi
    bash scripts/release-beta.sh 2>&1 | tee .build/release-clean.log
)

# Keep the release assets available after the temporary checkout is removed.
mkdir -p "$(dirname "$artifact_prefix")"
artifact_dir=$(mktemp -d "$artifact_prefix.XXXXXXXX")
cp "$worktree/dist/$dmg_name" "$worktree/dist/$dmg_name.sha256" "$worktree/dist/README-beta.txt" "$artifact_dir/"
(
    cd "$artifact_dir"
    shasum -c "$dmg_name.sha256"
)
dmg="$artifact_dir/$dmg_name"
size=$(stat -f '%z' "$dmg")
checksum=$(shasum -a 256 "$dmg")
printf 'DMG: %s\nРазмер: %s байт\nSHA-256: %s\n' "$dmg" "$size" "${checksum%% *}"

printf 'Удалить временный worktree %s? [y/N] ' "$worktree" >&2
reply=
IFS= read -r reply || reply=
case "$reply" in
    y|Y|yes|YES|да|Да|ДА)
        status=$(git -C "$worktree" status --porcelain)
        [[ -z "$status" ]] || fail 'во временном worktree появились правки'
        git worktree remove --force -- "$worktree"
        printf 'Worktree удалён: %s\n' "$worktree"
        ;;
    *)
        printf '\nWorktree сохранён: %s\n' "$worktree"
        ;;
esac
