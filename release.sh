#!/bin/bash
# 发布新版本到 GitHub Releases，App 里的"检查更新"会据此提示用户更新。
#
#   1. 改 VERSION 里的版本号，在 CHANGELOG.md 顶部写这一版的说明（以 "## <版本号>" 开头）
#   2. 提交并推送代码
#   3. ./release.sh            发布测试版（GitHub 上标为 Pre-release）
#      ./release.sh --stable   发布正式版
#
# 需要 GitHub 的访问令牌：环境变量 GITHUB_TOKEN，没有时用 git 保存的 github.com 凭据。
set -euo pipefail
cd "$(dirname "$0")"

REPO="wenjune/PaperReadAssistant"
VERSION=$(tr -d '[:space:]' < VERSION)
TAG="v$VERSION"
PRE=true; [ "${1:-}" = "--stable" ] && PRE=false
NAME="论文带读助手"
ZIP="dist/PaperReader-$VERSION-arm64.zip"

[ -z "$(git status --porcelain)" ] || { echo "还有没提交的改动，先提交再发布"; exit 1; }
git fetch -q origin
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "本地和 origin/main 不一致，先推送"; exit 1; }
git rev-parse "$TAG" >/dev/null 2>&1 && { echo "标签 $TAG 已经存在，先改 VERSION"; exit 1; }

# 这一版的说明：CHANGELOG.md 里 "## 版本号" 到下一个 "## " 之间的内容
NOTES=$(awk -v v="## $VERSION" 'index($0, v)==1 {f=1; next} /^## / {if (f) exit} f' CHANGELOG.md)
[ -n "$NOTES" ] || { echo "CHANGELOG.md 里没有 \"## $VERSION\" 这一节"; exit 1; }

TOKEN="${GITHUB_TOKEN:-}"
if [ -z "$TOKEN" ]; then
    TOKEN=$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null | sed -n 's/^password=//p')
fi
[ -n "$TOKEN" ] || { echo "没有 GitHub 令牌：设置 GITHUB_TOKEN，或者先用 git 推送一次让系统记住凭据"; exit 1; }

echo "==> 构建 $VERSION"
./build.sh >/dev/null
rm -f "$ZIP"
ditto -c -k --keepParent "dist/$NAME.app" "$ZIP"
SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
echo "    $ZIP  $(du -h "$ZIP" | cut -f1)  sha256 $SHA"

echo "==> 打标签 $TAG"
git tag -a "$TAG" -m "$NAME $VERSION"
git push -q origin "$TAG"

echo "==> 创建 GitHub Release"
BODY=$(python3 -c 'import json,sys; print(json.dumps({"tag_name": sys.argv[1], "name": sys.argv[2], "body": sys.argv[3], "prerelease": sys.argv[4] == "true", "draft": False}))' \
    "$TAG" "$VERSION$([ "$PRE" = true ] && echo ' 测试版')" "$NOTES"$'\n\n'"安装包 SHA-256：\`$SHA\`" "$PRE")
RESP=$(curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$REPO/releases" -d "$BODY")
ID=$(printf '%s' "$RESP" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id", ""))')
[ -n "$ID" ] || { echo "创建 Release 失败：$(printf '%s' "$RESP" | head -c 300)"; exit 1; }

echo "==> 上传安装包"
UP=$(curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/zip" --data-binary @"$ZIP" \
    "https://uploads.github.com/repos/$REPO/releases/$ID/assets?name=$(basename "$ZIP")")
printf '%s' "$UP" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("    " + d.get("browser_download_url", "上传失败：" + str(d)[:200]))'
echo "==> 完成：https://github.com/$REPO/releases/tag/$TAG"
