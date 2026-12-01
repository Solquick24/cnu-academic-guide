#!/usr/bin/env bash
# 3주차: S3 Vectors 인덱스와 Bedrock 지식 기반을 만들고 S3 문서 버킷(raw/)을 동기화한다.
# fetch-docs.sh 다음에 실행한다: ./infra/setup-kb.sh
# 이미 만든 리소스는 건너뛰고, 실행할 때마다 동기화(수집 작업)를 한 번 돌린다.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/config.env"
export AWS_DEFAULT_REGION="$REGION"

fill() {  # 정책 템플릿의 자리표시자를 실제 값으로 바꾼다
  sed -e "s|__REGION__|$REGION|g" -e "s|__ACCOUNT_ID__|$ACCOUNT_ID|g" \
      -e "s|__DOCS_BUCKET__|$DOCS_BUCKET|g" -e "s|__EMBED_MODEL_ID__|$EMBED_MODEL_ID|g" \
      -e "s|__INDEX_ARN__|${INDEX_ARN:-}|g" "$1"
}

# 1) S3 Vectors: 벡터 버킷과 인덱스(Titan V2 1024차원, 코사인)
if aws s3vectors get-vector-bucket --vector-bucket-name "$VECTOR_BUCKET" >/dev/null 2>&1; then
  echo "[S3 Vectors] $VECTOR_BUCKET 이미 있음"
else
  aws s3vectors create-vector-bucket --vector-bucket-name "$VECTOR_BUCKET" >/dev/null
  echo "[S3 Vectors] $VECTOR_BUCKET 생성"
fi
if aws s3vectors get-index --vector-bucket-name "$VECTOR_BUCKET" --index-name "$VECTOR_INDEX" >/dev/null 2>&1; then
  echo "[S3 Vectors] 인덱스 $VECTOR_INDEX 이미 있음"
else
  # 지식 기반이 넣는 본문(AMAZON_BEDROCK_TEXT)은 필터용 메타데이터 2KB 제한을 넘기 쉬워서 필터 대상에서 뺀다
  aws s3vectors create-index --vector-bucket-name "$VECTOR_BUCKET" --index-name "$VECTOR_INDEX" \
    --data-type float32 --dimension "$EMBED_DIM" --distance-metric cosine \
    --metadata-configuration '{"nonFilterableMetadataKeys":["AMAZON_BEDROCK_TEXT","AMAZON_BEDROCK_METADATA"]}' >/dev/null
  echo "[S3 Vectors] 인덱스 $VECTOR_INDEX 생성 (${EMBED_DIM}차원, cosine)"
fi
INDEX_ARN=$(aws s3vectors get-index --vector-bucket-name "$VECTOR_BUCKET" --index-name "$VECTOR_INDEX" \
  --query index.indexArn --output text)

# 2) 지식 기반 서비스 역할: 임베딩 모델 호출, raw/ 문서 읽기, 이 인덱스 쓰기만 허용
if aws iam get-role --role-name "$KB_ROLE" >/dev/null 2>&1; then
  echo "[IAM] $KB_ROLE 이미 있음"
else
  aws iam create-role --role-name "$KB_ROLE" \
    --assume-role-policy-document "$(fill "$SCRIPT_DIR/policies/kb-trust.json")" \
    --description "CNU academic guide Bedrock knowledge base role" \
    --tags Key=Project,Value="$PROJECT_TAG" Key=Week,Value="$WEEK3_TAG" >/dev/null
  echo "[IAM] $KB_ROLE 생성"
fi
aws iam put-role-policy --role-name "$KB_ROLE" --policy-name CnuGuide-KbAccess \
  --policy-document "$(fill "$SCRIPT_DIR/policies/kb-access.json")"
KB_ROLE_ARN=$(aws iam get-role --role-name "$KB_ROLE" --query Role.Arn --output text)
echo "[IAM] 인라인 정책 CnuGuide-KbAccess 적용"

# 3) 지식 기반
KB_ID=$(aws bedrock-agent list-knowledge-bases \
  --query "knowledgeBaseSummaries[?name=='$KB_NAME'].knowledgeBaseId | [0]" --output text)
if [ -z "$KB_ID" ] || [ "$KB_ID" = "None" ]; then
  KB_CONF=$(printf '{"type":"VECTOR","vectorKnowledgeBaseConfiguration":{"embeddingModelArn":"arn:aws:bedrock:%s::foundation-model/%s","embeddingModelConfiguration":{"bedrockEmbeddingModelConfiguration":{"dimensions":%s,"embeddingDataType":"FLOAT32"}}}}' \
    "$REGION" "$EMBED_MODEL_ID" "$EMBED_DIM")
  STORE_CONF=$(printf '{"type":"S3_VECTORS","s3VectorsConfiguration":{"indexArn":"%s"}}' "$INDEX_ARN")
  # 방금 만든 역할은 전파에 몇 초 걸리므로 실패하면 다시 시도한다
  for i in 1 2 3 4 5 6; do
    if KB_ID=$(aws bedrock-agent create-knowledge-base --name "$KB_NAME" \
        --description "CNU academic regulations and course registration documents" \
        --role-arn "$KB_ROLE_ARN" --knowledge-base-configuration "$KB_CONF" \
        --storage-configuration "$STORE_CONF" \
        --tags Project="$PROJECT_TAG",Week="$WEEK3_TAG" \
        --query knowledgeBase.knowledgeBaseId --output text 2>/tmp/kb-err); then
      break
    fi
    if [ "$i" -eq 6 ]; then cat /tmp/kb-err; exit 1; fi
    echo "[KB] 생성 재시도 ($i/6): $(tail -1 /tmp/kb-err)"; sleep 10
  done
  echo "[KB] $KB_NAME 생성 ($KB_ID)"
else
  echo "[KB] $KB_NAME 이미 있음 ($KB_ID)"
fi
for i in $(seq 1 30); do
  STATUS=$(aws bedrock-agent get-knowledge-base --knowledge-base-id "$KB_ID" --query knowledgeBase.status --output text)
  [ "$STATUS" = "ACTIVE" ] && break
  [ "$STATUS" = "FAILED" ] && { aws bedrock-agent get-knowledge-base --knowledge-base-id "$KB_ID" --query knowledgeBase.failureReasons; exit 1; }
  sleep 5
done
save_state KB_ID "$KB_ID"

# 4) 데이터 소스: 문서 버킷 raw/ 아래, 300토큰 고정 청크, 겹침 20%
DS_ID=$(aws bedrock-agent list-data-sources --knowledge-base-id "$KB_ID" \
  --query "dataSourceSummaries[?name=='$KB_DATA_SOURCE'].dataSourceId | [0]" --output text)
if [ -z "$DS_ID" ] || [ "$DS_ID" = "None" ]; then
  DS_ID=$(aws bedrock-agent create-data-source --knowledge-base-id "$KB_ID" --name "$KB_DATA_SOURCE" \
    --data-source-configuration "{\"type\":\"S3\",\"s3Configuration\":{\"bucketArn\":\"arn:aws:s3:::$DOCS_BUCKET\",\"inclusionPrefixes\":[\"raw/\"]}}" \
    --vector-ingestion-configuration "{\"chunkingConfiguration\":{\"chunkingStrategy\":\"FIXED_SIZE\",\"fixedSizeChunkingConfiguration\":{\"maxTokens\":$CHUNK_MAX_TOKENS,\"overlapPercentage\":$CHUNK_OVERLAP_PCT}}}" \
    --data-deletion-policy DELETE --query dataSource.dataSourceId --output text)
  echo "[KB] 데이터 소스 $KB_DATA_SOURCE 생성 ($DS_ID)"
else
  echo "[KB] 데이터 소스 $KB_DATA_SOURCE 이미 있음 ($DS_ID)"
fi
save_state DS_ID "$DS_ID"

# 5) 동기화(수집 작업): S3 문서를 청크로 나누고 임베딩해 인덱스에 넣는다
JOB_ID=$(aws bedrock-agent start-ingestion-job --knowledge-base-id "$KB_ID" --data-source-id "$DS_ID" \
  --query ingestionJob.ingestionJobId --output text)
echo "[KB] 동기화 시작 ($JOB_ID)"
while true; do
  JOB_STATUS=$(aws bedrock-agent get-ingestion-job --knowledge-base-id "$KB_ID" --data-source-id "$DS_ID" \
    --ingestion-job-id "$JOB_ID" --query ingestionJob.status --output text)
  case "$JOB_STATUS" in COMPLETE|FAILED|STOPPED) break ;; esac
  sleep 10
done
aws bedrock-agent get-ingestion-job --knowledge-base-id "$KB_ID" --data-source-id "$DS_ID" \
  --ingestion-job-id "$JOB_ID" --query '{status:ingestionJob.status,stats:ingestionJob.statistics,failures:ingestionJob.failureReasons}'
[ "$JOB_STATUS" = "COMPLETE" ] || exit 1
echo "== setup-kb 완료 (KB_ID=$KB_ID). 다음: ./infra/deploy-api.sh"
