# 签名配置模板:复制为 Tools/signing.local.sh(已在 .gitignore,不会入库)后填上自己的值。
# dev.sh / release.sh / build_module.sh 启动时会自动 source 它;也可以直接 export 同名环境变量。

# 开发团队号(Developer ID 证书括号里的 10 位)。release.sh / 正式模块包必填,Debug 可不填。
export PBOX_TEAM_ID=""

# 签名身份。Debug 留空 = ad-hoc;填固定证书后系统授权(屏幕录制等)不会每次重编都失效。
# 例:"Apple Development: 名字 (XXXXXXXXXX)" 或 "Developer ID Application: 名字 (TEAMID)"
export PBOX_SIGN_IDENTITY=""

# 正式模块包的 ed25519 私钥文件(32 字节种子 hex)
# export PBOX_MODULE_KEY="$HOME/.config/baohe/module_key.txt"
