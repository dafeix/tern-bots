#!/bin/bash
# Reads a skill file on stdin and asks Pi's own frontmatter parser whether Pi would load it.
# Prints the reason and exits 3 when Pi would skip it; exits 0 when it loads or Pi is not installed.
set -uo pipefail
pi=$(command -v pi) || exit 0
lib="$(dirname "$(realpath "$pi")")/../utils/frontmatter.js"
[[ -f $lib ]] || exit 0
exec node --input-type=module -e '
const { readFileSync } = await import("node:fs");
const { parseFrontmatter } = await import(process.argv[1]);
const text = readFileSync(0, "utf8");
let reason = null;
try {
  const d = parseFrontmatter(text).frontmatter.description;
  if (typeof d !== "string" || d.trim() === "") reason = "description 为空或不是文字";
} catch (e) {
  reason = "frontmatter 解析失败：" + (e instanceof Error ? e.message.split("\n")[0] : String(e));
}
if (reason) { console.log(reason); process.exit(3); }
' "$lib"
