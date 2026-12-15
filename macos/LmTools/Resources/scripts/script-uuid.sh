#!/bin/zsh
# @lm.title UUID 生成器
# @lm.title.en UUID Generator
# @lm.keyword uuid
# @lm.icon number.square
# @lm.mode paste
# @lm.description 生成一个小写的 UUID，粘贴到前台 App
# @lm.description.en Generate a lowercase UUID and paste it into the front app
/usr/bin/uuidgen | /usr/bin/tr '[:upper:]' '[:lower:]'
