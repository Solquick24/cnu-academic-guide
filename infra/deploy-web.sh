#!/usr/bin/env bash
# 3주차: 웹 화면(web/)을 비공개 S3 버킷에 올리고 CloudFront(OAC)로 HTTPS 배포한다.
# deploy-api.sh 다음에 실행한다: ./infra/deploy-web.sh
# 다시 실행하면 화면 파일과 config.js만 새로 올린다.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/config.env"
export AWS_DEFAULT_REGION="$REGION"

API_ID=$(aws apigatewayv2 get-apis --query "Items[?Name=='$API_NAME'].ApiId | [0]" --output text)
API_URL=$(aws apigatewayv2 get-api --api-id "$API_ID" --query ApiEndpoint --output text)

# 1) 웹 버킷: 퍼블릭 차단, CloudFront만 읽게 한다
if aws s3api head-bucket --bucket "$WEB_BUCKET" 2>/dev/null; then
  echo "[S3] $WEB_BUCKET 이미 있음"
else
  aws s3api create-bucket --bucket "$WEB_BUCKET" \
    --create-bucket-configuration LocationConstraint="$REGION" >/dev/null
  echo "[S3] $WEB_BUCKET 생성"
fi
aws s3api put-public-access-block --bucket "$WEB_BUCKET" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-encryption --bucket "$WEB_BUCKET" --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'
aws s3api put-bucket-tagging --bucket "$WEB_BUCKET" --tagging \
  "TagSet=[{Key=Project,Value=$PROJECT_TAG},{Key=Week,Value=$WEEK3_TAG}]"

# 2) Origin Access Control
OAC_ID=$(aws cloudfront list-origin-access-controls \
  --query "OriginAccessControlList.Items[?Name=='$WEB_OAC_NAME'].Id | [0]" --output text)
if [ -z "$OAC_ID" ] || [ "$OAC_ID" = "None" ]; then
  OAC_ID=$(aws cloudfront create-origin-access-control --origin-access-control-config \
    "Name=$WEB_OAC_NAME,Description=CNU guide web,SigningProtocol=sigv4,SigningBehavior=always,OriginAccessControlOriginType=s3" \
    --query OriginAccessControl.Id --output text)
  echo "[CloudFront] OAC $WEB_OAC_NAME 생성 ($OAC_ID)"
fi

# 3) 배포: HTTPS 리디렉션, CachingOptimized, 기본 루트 index.html
DIST_ID=$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?Comment=='$WEB_DIST_COMMENT'].Id | [0]" --output text)
if [ -z "$DIST_ID" ] || [ "$DIST_ID" = "None" ]; then
  DIST_CONF=$(python3 - "$WEB_BUCKET" "$REGION" "$OAC_ID" "$WEB_DIST_COMMENT" "$PROJECT_TAG" "$WEEK3_TAG" <<'PY'
import json, sys, time
bucket, region, oac, comment, project, week = sys.argv[1:7]
origin_id = f"s3-{bucket}"
print(json.dumps({
    "DistributionConfig": {
        "CallerReference": f"{comment}-{int(time.time())}",
        "Comment": comment,
        "Enabled": True,
        "DefaultRootObject": "index.html",
        "HttpVersion": "http2and3",
        "PriceClass": "PriceClass_200",
        "Origins": {"Quantity": 1, "Items": [{
            "Id": origin_id,
            "DomainName": f"{bucket}.s3.{region}.amazonaws.com",
            "OriginAccessControlId": oac,
            "S3OriginConfig": {"OriginAccessIdentity": ""},
        }]},
        "DefaultCacheBehavior": {
            "TargetOriginId": origin_id,
            "ViewerProtocolPolicy": "redirect-to-https",
            "CachePolicyId": "658327ea-f89d-4fab-a63d-7e88639e58f6",
            "Compress": True,
            "AllowedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"],
                               "CachedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"]}},
        },
    },
    "Tags": {"Items": [{"Key": "Project", "Value": project}, {"Key": "Week", "Value": week}]},
}))
PY
)
  DIST_ID=$(aws cloudfront create-distribution-with-tags --distribution-config-with-tags "$DIST_CONF" \
    --query Distribution.Id --output text)
  echo "[CloudFront] 배포 생성 ($DIST_ID)"
else
  echo "[CloudFront] 배포 이미 있음 ($DIST_ID)"
fi
DIST_ARN="arn:aws:cloudfront::$ACCOUNT_ID:distribution/$DIST_ID"
WEB_DOMAIN=$(aws cloudfront get-distribution --id "$DIST_ID" --query Distribution.DomainName --output text)
save_state DIST_ID "$DIST_ID"
save_state WEB_URL "https://$WEB_DOMAIN"

# 4) 버킷 정책: 이 배포에서 오는 읽기만 허용
aws s3api put-bucket-policy --bucket "$WEB_BUCKET" --policy "$(cat <<JSON
{"Version":"2012-10-17","Statement":[{"Sid":"AllowCloudFrontOAC","Effect":"Allow",
"Principal":{"Service":"cloudfront.amazonaws.com"},"Action":"s3:GetObject",
"Resource":"arn:aws:s3:::$WEB_BUCKET/*","Condition":{"StringEquals":{"AWS:SourceArn":"$DIST_ARN"}}}]}
JSON
)"
echo "[S3] 버킷 정책: CloudFront OAC 읽기만 허용"

# 5) 화면 파일 업로드. 바로 반영되도록 캐시는 매번 검사(no-cache)로 둔다
printf 'window.APP_CONFIG = { apiBase: "%s" };\n' "$API_URL" > "$ROOT_DIR/web/config.js"
aws s3 cp "$ROOT_DIR/web/index.html" "s3://$WEB_BUCKET/index.html" \
  --content-type "text/html; charset=utf-8" --cache-control "no-cache" --only-show-errors
aws s3 cp "$ROOT_DIR/web/config.js" "s3://$WEB_BUCKET/config.js" \
  --content-type "application/javascript; charset=utf-8" --cache-control "no-cache" --only-show-errors
echo "[S3] index.html, config.js 업로드 (API $API_URL)"

# 6) API CORS: 이 웹 주소에서 오는 요청만 허용
aws apigatewayv2 update-api --api-id "$API_ID" --cors-configuration \
  "{\"AllowOrigins\":[\"https://$WEB_DOMAIN\"],\"AllowMethods\":[\"GET\",\"POST\",\"OPTIONS\"],\"AllowHeaders\":[\"content-type\"],\"MaxAge\":300}" >/dev/null
echo "[API] CORS 허용 출처를 https://$WEB_DOMAIN 으로 제한"

STATUS=$(aws cloudfront get-distribution --id "$DIST_ID" --query Distribution.Status --output text)
if [ "$STATUS" != "Deployed" ]; then
  echo "[CloudFront] 엣지 배포 대기 중 (보통 3~5분)..."
  aws cloudfront wait distribution-deployed --id "$DIST_ID"
fi
echo "== 웹 배포 완료: https://$WEB_DOMAIN"
