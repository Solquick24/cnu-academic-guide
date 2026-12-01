#!/usr/bin/env bash
# 배포한 API를 대표 질문으로 호출해 동작을 확인한다: ./infra/smoke-test.sh [API 주소]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
API_URL="${1:-$(cat "$ROOT_DIR/.api-endpoint")}"

# 답변과 출처만 보기 좋게 찍는다
read -r -d '' SHOW_CHAT <<'PY' || true
import json, sys
d = json.load(sys.stdin)
if "answer" not in d:
    print(json.dumps(d, ensure_ascii=False, indent=2))
    sys.exit()
print("답변:", d["answer"])
for s in d["sources"]:
    page = " p.%s" % s["page"] if s.get("page") else ""
    print("  [%s] %s%s (관련도 %s)" % (s["index"], s["title"], page, s["score"]))
print("응답 시간: %sms" % d["latencyMs"])
PY
show_chat() { python3 -c "$SHOW_CHAT"; }

echo "### GET $API_URL/health"
curl -sS "$API_URL/health" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["status"], d["version"], json.dumps(d["checks"]["rag_config"], ensure_ascii=False))'

QUESTIONS=(
  "졸업하려면 몇 학점을 들어야 하나요?"
  "한 학기에 최대 몇 학점까지 수강신청할 수 있나요?"
  "재수강은 어떤 성적부터 할 수 있고 최고 성적은 얼마인가요?"
  "학식 메뉴 알려줘"
)
for Q in "${QUESTIONS[@]}"; do
  echo
  echo "### 질문: $Q"
  BODY=$(python3 -c 'import json,sys; print(json.dumps({"sessionId":"smoke-test","question":sys.argv[1]}, ensure_ascii=False))' "$Q")
  curl -sS -X POST "$API_URL/chat" -H 'Content-Type: application/json' -d "$BODY" | show_chat
done

echo
echo "### POST $API_URL/chat (빈 질문 -> 400 이어야 함)"
curl -sS -o /dev/null -w 'HTTP %{http_code}\n' -X POST "$API_URL/chat" \
  -H 'Content-Type: application/json' -d '{"question":""}'
