#!/bin/zsh
# @lm.title URL 编码 & 解码
# @lm.title.en URL Encode & Decode
# @lm.keyword url
# @lm.icon link
# @lm.mode list
# @lm.description 百分号编码和解码，各一条
# @lm.description.en Percent-encode and decode, one result each
# @lm.argument1 文字
# @lm.argument1.en Text
#
# 输出 Script Filter 那种 JSON（title 显示、arg 是 ↩ 粘贴的），解出来带换行的也是一条。
# 说的话按 Lm Tools 的界面语言（LM_LANGUAGE）。

/usr/bin/osascript -l JavaScript - "$1" "$LM_LANGUAGE" <<'JS'
function run(argv) {
  const text = argv[0]
  const en = (argv[1] || "").startsWith("en")
  const items = [
    { title: encodeURIComponent(text), subtitle: en ? "Encoded" : "编码", arg: encodeURIComponent(text) },
  ]
  try {
    const decoded = decodeURIComponent(text.replace(/\+/g, " "))
    items.push({ title: decoded.replace(/\n/g, " ⏎ "), subtitle: en ? "Decoded" : "解码", arg: decoded })
  } catch (error) {
    items.push(en
      ? { title: "Can’t decode", subtitle: "Not percent-encoded", valid: false }
      : { title: "解不出来", subtitle: "不是百分号编码", valid: false })
  }
  return JSON.stringify({ items })
}
JS
