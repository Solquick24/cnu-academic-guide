#!/usr/bin/env bash
# 이 프로젝트가 만든 리소스(2주차 + 3주차)를 모두 지운다. 프로젝트를 접을 때만 실행한다.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/config.env"
export AWS_DEFAULT_REGION="$REGION"

echo "삭제 대상: CloudFront 배포($WEB_DIST_COMMENT), OAC, S3 $WEB_BUCKET,"
echo "          지식 기반 $KB_NAME, S3 Vectors $VECTOR_BUCKET, IAM 역할 $KB_ROLE,"
echo "          API $API_NAME, Lambda $LAMBDA_NAME, 로그 그룹, IAM 역할 $LAMBDA_ROLE,"
echo "          DynamoDB $CHAT_TABLE, S3 $DOCS_BUCKET(모든 버전 포함),"
echo "          대시보드 $DASHBOARD_NAME, 알람 $ALARM_PREFIX-*, 로그 그룹 $ACCESS_LOG_GROUP"
read -r -p "정말 삭제할까요? (y/N) " ANSWER
[ "$ANSWER" = "y" ] || { echo "취소"; exit 0; }

empty_bucket() {  # 버전 관리 버킷까지 비운다
  for KIND in Versions DeleteMarkers; do
    OBJS=$(aws s3api list-object-versions --bucket "$1" \
      --query "{Objects: $KIND[].{Key:Key,VersionId:VersionId}}" --output json)
    if [ "$(echo "$OBJS" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["Objects"] or []))')" -gt 0 ]; then
      aws s3api delete-objects --bucket "$1" --delete "$OBJS" >/dev/null
    fi
  done
}

# 4주차: 대시보드, 알람, API 액세스 로그
aws cloudwatch delete-dashboards --dashboard-names "$DASHBOARD_NAME" 2>/dev/null && echo "[CloudWatch] 대시보드 삭제" || true
ALARMS=$(aws cloudwatch describe-alarms --alarm-name-prefix "$ALARM_PREFIX-" --query 'MetricAlarms[].AlarmName' --output text)
if [ -n "$ALARMS" ]; then aws cloudwatch delete-alarms --alarm-names $ALARMS && echo "[CloudWatch] 알람 삭제: $ALARMS"; fi
aws logs delete-log-group --log-group-name "$ACCESS_LOG_GROUP" 2>/dev/null && echo "[Logs] $ACCESS_LOG_GROUP 삭제" || true

# 3주차: 웹(CloudFront는 끄고 배포 완료를 기다린 뒤 지운다)
DIST_ID=$(aws cloudfront list-distributions --query "DistributionList.Items[?Comment=='$WEB_DIST_COMMENT'].Id | [0]" --output text)
if [ -n "$DIST_ID" ] && [ "$DIST_ID" != "None" ]; then
  ETAG=$(aws cloudfront get-distribution-config --id "$DIST_ID" --query ETag --output text)
  aws cloudfront get-distribution-config --id "$DIST_ID" --query DistributionConfig --output json \
    | python3 -c 'import json,sys; c=json.load(sys.stdin); c["Enabled"]=False; print(json.dumps(c))' > /tmp/dist-off.json
  aws cloudfront update-distribution --id "$DIST_ID" --if-match "$ETAG" --distribution-config file:///tmp/dist-off.json >/dev/null
  echo "[CloudFront] 배포 비활성화, 반영 대기..."
  aws cloudfront wait distribution-deployed --id "$DIST_ID"
  ETAG=$(aws cloudfront get-distribution --id "$DIST_ID" --query ETag --output text)
  aws cloudfront delete-distribution --id "$DIST_ID" --if-match "$ETAG" && echo "[CloudFront] 배포 삭제"
fi
OAC_ID=$(aws cloudfront list-origin-access-controls --query "OriginAccessControlList.Items[?Name=='$WEB_OAC_NAME'].Id | [0]" --output text)
if [ -n "$OAC_ID" ] && [ "$OAC_ID" != "None" ]; then
  ETAG=$(aws cloudfront get-origin-access-control --id "$OAC_ID" --query ETag --output text)
  aws cloudfront delete-origin-access-control --id "$OAC_ID" --if-match "$ETAG" && echo "[CloudFront] OAC 삭제"
fi
if aws s3api head-bucket --bucket "$WEB_BUCKET" 2>/dev/null; then
  empty_bucket "$WEB_BUCKET"; aws s3 rm "s3://$WEB_BUCKET" --recursive --only-show-errors
  aws s3api delete-bucket --bucket "$WEB_BUCKET" && echo "[S3] $WEB_BUCKET 삭제"
fi

# 3주차: 지식 기반, 벡터 인덱스, 역할
KB_ID=$(aws bedrock-agent list-knowledge-bases --query "knowledgeBaseSummaries[?name=='$KB_NAME'].knowledgeBaseId | [0]" --output text)
if [ -n "$KB_ID" ] && [ "$KB_ID" != "None" ]; then
  for DS in $(aws bedrock-agent list-data-sources --knowledge-base-id "$KB_ID" --query 'dataSourceSummaries[].dataSourceId' --output text); do
    aws bedrock-agent delete-data-source --knowledge-base-id "$KB_ID" --data-source-id "$DS" >/dev/null
  done
  sleep 10
  aws bedrock-agent delete-knowledge-base --knowledge-base-id "$KB_ID" >/dev/null && echo "[KB] $KB_NAME 삭제"
fi
aws s3vectors delete-index --vector-bucket-name "$VECTOR_BUCKET" --index-name "$VECTOR_INDEX" 2>/dev/null && echo "[S3 Vectors] 인덱스 삭제" || true
aws s3vectors delete-vector-bucket --vector-bucket-name "$VECTOR_BUCKET" 2>/dev/null && echo "[S3 Vectors] 버킷 삭제" || true
aws iam delete-role-policy --role-name "$KB_ROLE" --policy-name CnuGuide-KbAccess 2>/dev/null || true
aws iam delete-role --role-name "$KB_ROLE" 2>/dev/null && echo "[IAM] $KB_ROLE 삭제" || true

# 2주차: API, Lambda, 로그, 역할, 테이블, 문서 버킷
API_ID=$(aws apigatewayv2 get-apis --query "Items[?Name=='$API_NAME'].ApiId | [0]" --output text)
if [ "$API_ID" != "None" ] && [ -n "$API_ID" ]; then aws apigatewayv2 delete-api --api-id "$API_ID" && echo "[API] 삭제"; fi

aws lambda delete-function --function-name "$LAMBDA_NAME" 2>/dev/null && echo "[Lambda] 삭제" || true
aws logs delete-log-group --log-group-name "/aws/lambda/$LAMBDA_NAME" 2>/dev/null && echo "[Logs] 삭제" || true

for P in CnuGuide-ChatApiAccess CnuGuide-RagAccess; do
  aws iam delete-role-policy --role-name "$LAMBDA_ROLE" --policy-name "$P" 2>/dev/null || true
done
aws iam delete-role --role-name "$LAMBDA_ROLE" 2>/dev/null && echo "[IAM] $LAMBDA_ROLE 삭제" || true

aws dynamodb delete-table --table-name "$CHAT_TABLE" >/dev/null 2>&1 && echo "[DynamoDB] 삭제" || true

if aws s3api head-bucket --bucket "$DOCS_BUCKET" 2>/dev/null; then
  empty_bucket "$DOCS_BUCKET"
  aws s3api delete-bucket --bucket "$DOCS_BUCKET" && echo "[S3] $DOCS_BUCKET 삭제"
fi
rm -f "$ROOT_DIR/.api-endpoint" "$STATE_FILE" "$ROOT_DIR/web/config.js"
echo "== 정리 완료"
