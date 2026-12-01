#!/usr/bin/env bash
# 3주차: docs/sources.tsv 에 적은 충남대학교 공개 학사 문서를 내려받아 S3 문서 버킷 raw/ 아래에 올린다.
# 문서마다 <파일>.metadata.json 을 같이 올려서 지식 기반 검색 결과에 제목, 분류, 원문 주소가 붙게 한다.
# 원문 PDF는 학교 자료라서 저장소에 넣지 않고 이 스크립트로 받는다: ./infra/fetch-docs.sh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/config.env"
export AWS_DEFAULT_REGION="$REGION"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# 2주차에 넣은 환경 확인용 샘플은 실제 학사 문서가 아니므로 검색 대상에서 뺀다
if aws s3api head-object --bucket "$DOCS_BUCKET" --key raw/sample/test-guide.md >/dev/null 2>&1; then
  aws s3 rm "s3://$DOCS_BUCKET/raw/sample/test-guide.md" --only-show-errors
  echo "[S3] raw/sample/test-guide.md 삭제 (테스트 문서)"
fi

tail -n +2 "$ROOT_DIR/docs/sources.tsv" | while IFS=$'\t' read -r KEY TITLE CATEGORY YEAR URL; do
  [ -z "$KEY" ] && continue
  FILE="$WORK_DIR/$(basename "$KEY")"
  curl -fsSL --retry 3 -A "Mozilla/5.0 (cnu-academic-guide)" -o "$FILE" "$URL"
  if [ "$(head -c 4 "$FILE")" != "%PDF" ]; then
    echo "[오류] PDF가 아닙니다: $URL"; exit 1
  fi
  SIZE=$(stat -c %s "$FILE")
  PAGES=$(python3 -c "import re,sys; d=open(sys.argv[1],'rb').read(); print(len(re.findall(rb'/Type\s*/Page[^s]', d)))" "$FILE")
  python3 - "$TITLE" "$CATEGORY" "$YEAR" "$URL" > "$FILE.metadata.json" <<'PY'
import json, sys
title, category, year, url = sys.argv[1:5]
print(json.dumps({"metadataAttributes": {
    "title": title, "category": category, "year": int(year), "source_url": url,
}}, ensure_ascii=False))
PY
  aws s3 cp "$FILE" "s3://$DOCS_BUCKET/raw/$KEY" --content-type application/pdf --only-show-errors
  aws s3 cp "$FILE.metadata.json" "s3://$DOCS_BUCKET/raw/$KEY.metadata.json" \
    --content-type "application/json; charset=utf-8" --only-show-errors
  printf '[S3] raw/%s (%s KB, 약 %s쪽) %s\n' "$KEY" "$((SIZE / 1024))" "$PAGES" "$TITLE"
done

echo "== 문서 업로드 완료. 다음: ./infra/setup-kb.sh (이미 만들었으면 동기화만 다시 실행)"
