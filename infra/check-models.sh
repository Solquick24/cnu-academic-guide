#!/usr/bin/env bash
# 이 리전에서 쓸 수 있는 Claude 추론 프로필을 보여 주고, 지정한 프로필로 짧은 호출을 해 본다.
# 사용: ./infra/check-models.sh            (목록만)
#       ./infra/check-models.sh <프로필ID>  (목록 + 호출 시험)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/config.env"
export AWS_DEFAULT_REGION="$REGION"

echo "### $REGION 에서 쓸 수 있는 Anthropic 추론 프로필"
aws bedrock list-inference-profiles --type-equals SYSTEM_DEFINED \
  --query "inferenceProfileSummaries[?contains(inferenceProfileId, 'anthropic')].[inferenceProfileId,status]" \
  --output text | sort

echo "### 임베딩 모델 $EMBED_MODEL_ID"
aws bedrock get-foundation-model --model-identifier "$EMBED_MODEL_ID" \
  --query "modelDetails.[modelId,modelLifecycle.status]" --output text

if [ $# -ge 1 ]; then
  echo "### $1 호출 시험"
  aws bedrock-runtime converse --model-id "$1" \
    --messages '[{"role":"user","content":[{"text":"한 문장으로 자기소개해 줘."}]}]' \
    --inference-config '{"maxTokens":100}' \
    --query '{text: output.message.content[0].text, usage: usage}'
fi
