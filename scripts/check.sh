#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

for tool in luau-analyze luau-compile selene stylua shellcheck lune python3 node; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        printf 'Missing tool: %s\nInstall with: brew install luau lune stylua selene shellcheck python node\n' "$tool" >&2
        exit 1
    fi
done

luau_files=(host.luau window.luau blocks/*.luau lib/*.luau tests/*.luau)

printf '\n==> Luau syntax (plugin and tests)\n'
luau-compile --null --only-parse "${luau_files[@]}"

printf '\n==> Luau types (shared library)\n'
# The standalone CLI cannot load Tern's host declarations for window/block entrypoints.
luau-analyze lib/*.luau

printf '\n==> Selene\n'
selene "${luau_files[@]}"

printf '\n==> StyLua\n'
stylua --check "${luau_files[@]}"

printf '\n==> ShellCheck\n'
shellcheck ./*.sh lib/*.sh scripts/*.sh lib/agy-bin/agy lib/agy-bin/agy-upstream

printf '\n==> Lune tests\n'
for test_file in tests/*_test.luau; do
    lune run "$test_file"
done

printf '\n==> Team job store and CLI\n'
python3 -B tests/job_store_test.py
printf '\n==> Matter store and CLI\n'
python3 -B tests/matter_store_test.py
printf '\n==> Feishu ACP fixture tests\n'
python3 -B tests/feishu_test.py
printf '\n==> Local activity avatar generation tests\n'
python3 -I -B tests/activity_avatars_test.py
printf '\n==> AGY entry and Hindsight Node tests\n'
node --test tests/agy_entry_test.mjs tests/agy_memory_test.mjs tests/hindsight_opt_test.mjs

printf '\nAll checks passed.\n'
