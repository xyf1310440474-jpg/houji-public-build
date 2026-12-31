#!/bin/bash
# 把构建好的 AnyKernel3 zip 上传到本仓库 GitHub Release（固定 tag，覆盖同名 asset）。
# 用法: GH_TOKEN=xxx GITHUB_REPOSITORY=owner/repo bash upload_release.sh <zip路径> [tag]
# 产出永久直链: https://github.com/<repo>/releases/download/<tag>/<zip名>
set -euo pipefail
ZIP="$1"
TAG="${2:-memcomp-experimental}"
REPO="${GITHUB_REPOSITORY:?需要 GITHUB_REPOSITORY}"
TOKEN="${GH_TOKEN:?需要 GH_TOKEN}"
NAME="$(basename "$ZIP")"
API="https://api.github.com/repos/$REPO"

pyid() { python3 -c "import sys,json;print(json.load(sys.stdin).get('id','') or '')"; }

# 1. 取已有 release id（不存在则创建）
REL_ID="$(curl -fsS -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
  "$API/releases/tags/$TAG" 2>/dev/null | pyid || true)"

if [ -z "$REL_ID" ]; then
  BODY="$(python3 - "$TAG" <<'PY'
import json,sys
tag=sys.argv[1]
print(json.dumps({
  "tag_name": tag,
  "name": "memcomp 实验版（boot.img + vendor_boot.img 单包）",
  "prerelease": True,
  "body": "memcomp 内核（0001~0036 补丁：nakixii 底座 + Pulse tiered + 7.3/7.4 回移 + Zstd1.6 + perf；MODULE_SIG_PROTECT 关闭）。单刷 boot（vendor_boot 不动，内核对 zram/zsmalloc 返回 -EEXIST）。仅限同基线(houji 16012876)、bootloader 已解锁、已备份原厂 boot 的设备使用。"
}))
PY
)"
  REL_ID="$(curl -fsS -X POST -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
    "$API/releases" -d "$BODY" | pyid)"
fi
[ -n "$REL_ID" ] || { echo "::error::创建/获取 Release 失败"; exit 1; }
echo "release id=$REL_ID"

# 2. 删除同名旧 asset（clobber）
curl -fsS -H "Authorization: Bearer $TOKEN" "$API/releases/$REL_ID/assets" \
  | python3 -c "import sys,json;[print(a['id']) for a in json.load(sys.stdin) if a['name']==sys.argv[1]]" "$NAME" \
  | while read -r aid; do [ -n "$aid" ] && curl -fsS -X DELETE -H "Authorization: Bearer $TOKEN" "$API/releases/assets/$aid" && echo "deleted old asset $aid"; done

# 3. 上传
echo "上传 $NAME ($(wc -c < "$ZIP") B) ..."
curl -fsS -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/zip" \
  -H "Accept: application/vnd.github+json" \
  --data-binary "@$ZIP" \
  "https://uploads.github.com/repos/$REPO/releases/$REL_ID/assets?name=$NAME" \
  | python3 -c "import sys,json;d=json.load(sys.stdin);print('OK state=',d.get('state'),'url=',d.get('browser_download_url'))"
