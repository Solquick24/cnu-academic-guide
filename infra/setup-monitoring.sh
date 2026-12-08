#!/usr/bin/env bash
# [4주차] 서비스 모니터링 구성: API 액세스 로그, 알람, CloudWatch 대시보드
# deploy-api.sh 다음에 실행한다: ./infra/setup-monitoring.sh
# 다시 실행하면 같은 이름의 설정을 덮어쓴다.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/config.env"
export AWS_DEFAULT_REGION="$REGION"

API_ID=$(aws apigatewayv2 get-apis --query "Items[?Name=='$API_NAME'].ApiId | [0]" --output text)
if [ -z "$API_ID" ] || [ "$API_ID" = "None" ]; then echo "API $API_NAME 가 없다. deploy-api.sh 먼저 실행"; exit 1; fi
LAMBDA_LOG_GROUP="/aws/lambda/$LAMBDA_NAME"
TAGS="Project=$PROJECT_TAG,Week=$WEEK4_TAG"
echo "== API $API_NAME ($API_ID), Lambda $LAMBDA_NAME, 테이블 $CHAT_TABLE"

# 1) API Gateway 액세스 로그: 요청마다 경로, 상태 코드, 지연 시간을 JSON 한 줄로 남긴다
if [ "$(aws logs describe-log-groups --log-group-name-prefix "$ACCESS_LOG_GROUP" \
      --query "length(logGroups[?logGroupName=='$ACCESS_LOG_GROUP'])" --output text)" = "0" ]; then
  aws logs create-log-group --log-group-name "$ACCESS_LOG_GROUP" --tags "$TAGS"
  echo "[Logs] $ACCESS_LOG_GROUP 생성"
fi
aws logs put-retention-policy --log-group-name "$ACCESS_LOG_GROUP" --retention-in-days "$LOG_RETENTION_DAYS"
# status, responseLatency는 항상 숫자라 따옴표 없이 남겨 Logs Insights에서 바로 비교, 집계한다.
# integrationLatency 등은 통합까지 가지 못한 요청(404, 429)에서 "-" 가 들어가므로 문자열로 둔다.
ACCESS_FORMAT='{"requestId":"$context.requestId","ip":"$context.identity.sourceIp","requestTime":"$context.requestTime","routeKey":"$context.routeKey","path":"$context.path","status":$context.status,"responseLatency":$context.responseLatency,"integrationLatency":"$context.integrationLatency","integrationStatus":"$context.integrationStatus","responseLength":"$context.responseLength","errorMessage":"$context.error.message","integrationError":"$context.integrationErrorMessage","userAgent":"$context.identity.userAgent"}'
ACCESS_SETTINGS=$(python3 -c 'import json,sys; print(json.dumps({"DestinationArn": sys.argv[1], "Format": sys.argv[2]}))' \
  "arn:aws:logs:$REGION:$ACCOUNT_ID:log-group:$ACCESS_LOG_GROUP" "$ACCESS_FORMAT")
aws apigatewayv2 update-stage --api-id "$API_ID" --stage-name '$default' --access-log-settings "$ACCESS_SETTINGS" >/dev/null
echo "[API] \$default 스테이지 액세스 로그 -> $ACCESS_LOG_GROUP (${LOG_RETENTION_DAYS}일 보존)"

# 2) 알람 (알림 대상 없이 상태만 본다. 메일을 받으려면 SNS 주제를 만들어 --alarm-actions 에 넣는다)
put_alarm() {  # put_alarm 이름 설명 나머지 인자...
  local NAME="$ALARM_PREFIX-$1" DESC="$2"; shift 2
  aws cloudwatch put-metric-alarm --alarm-name "$NAME" --alarm-description "$DESC" \
    --period 300 --evaluation-periods 1 --treat-missing-data notBreaching \
    --tags Key=Project,Value="$PROJECT_TAG" Key=Week,Value="$WEEK4_TAG" "$@"
  echo "[Alarm] $NAME"
}
put_alarm Api-5xx "API 5xx(답변 생성 실패 502, 통합 오류 등)가 5분에 1건 이상" \
  --namespace AWS/ApiGateway --metric-name 5xx --dimensions Name=ApiId,Value="$API_ID" \
  --statistic Sum --threshold 1 --comparison-operator GreaterThanOrEqualToThreshold
put_alarm Api-4xx-High "API 4xx(잘못된 요청, 스로틀 429)가 5분에 10건 이상" \
  --namespace AWS/ApiGateway --metric-name 4xx --dimensions Name=ApiId,Value="$API_ID" \
  --statistic Sum --threshold 10 --comparison-operator GreaterThanOrEqualToThreshold
put_alarm Lambda-Errors "Chat API Lambda 처리되지 않은 오류(시간 초과 포함)가 5분에 1건 이상" \
  --namespace AWS/Lambda --metric-name Errors --dimensions Name=FunctionName,Value="$LAMBDA_NAME" \
  --statistic Sum --threshold 1 --comparison-operator GreaterThanOrEqualToThreshold
put_alarm Lambda-Duration-p95 "Chat API Lambda 실행 시간 p95가 20초 초과(제한 29초에 가까움)" \
  --namespace AWS/Lambda --metric-name Duration --dimensions Name=FunctionName,Value="$LAMBDA_NAME" \
  --extended-statistic p95 --threshold 20000 --comparison-operator GreaterThanThreshold

# 3) 대시보드: API, Lambda, Bedrock, DynamoDB 지표와 Logs Insights 결과를 한 화면에 둔다
DASH_FILE="$(mktemp)"
trap 'rm -f "$DASH_FILE"' EXIT
python3 - "$DASH_FILE" <<PY
import json, sys
R, API, FN, TABLE = "$REGION", "$API_ID", "$LAMBDA_NAME", "$CHAT_TABLE"
ACCOUNT, PREFIX = "$ACCOUNT_ID", "$ALARM_PREFIX"
LAMBDA_LOG, ACCESS_LOG = "$LAMBDA_LOG_GROUP", "$ACCESS_LOG_GROUP"
ENDPOINT = "${API_URL:-}"

def metric(x, y, title, metrics, stat="Sum", w=8, h=6, **extra):
    props = {"title": title, "region": R, "view": "timeSeries", "stat": stat, "period": 60, "metrics": metrics}
    props.update(extra)
    return {"type": "metric", "x": x, "y": y, "width": w, "height": h, "properties": props}

def logs(x, y, title, query, view="table", w=12, h=6):
    return {"type": "log", "x": x, "y": y, "width": w, "height": h,
            "properties": {"title": title, "region": R, "query": query, "view": view}}

def search(i, expr):
    return [{"expression": expr, "id": f"e{i}"}]

alarms = [f"arn:aws:cloudwatch:{R}:{ACCOUNT}:alarm:{PREFIX}-{n}"
          for n in ("Api-5xx", "Api-4xx-High", "Lambda-Errors", "Lambda-Duration-p95")]
w = [
    {"type": "text", "x": 0, "y": 0, "width": 12, "height": 3, "properties": {"markdown":
        "## CNU 학사 길잡이 운영 대시보드\n"
        f"API \`{API}\` ({ENDPOINT}) / Lambda \`{FN}\` / 대화 로그 \`{TABLE}\`\n\n"
        "지표는 1분 단위다. 아래쪽 표는 Logs Insights 결과로, 대시보드 시간 범위를 따른다."}},
    {"type": "alarm", "x": 12, "y": 0, "width": 12, "height": 3,
     "properties": {"title": "알람 상태", "alarms": alarms}},
    # API Gateway
    metric(0, 3, "API 요청 수", [["AWS/ApiGateway", "Count", "ApiId", API, {"label": "요청 수"}]]),
    metric(8, 3, "API 오류 응답", [["AWS/ApiGateway", "4xx", "ApiId", API, {"label": "4xx"}],
                                  ["AWS/ApiGateway", "5xx", "ApiId", API, {"label": "5xx", "color": "#d62728"}]]),
    metric(16, 3, "API 응답 시간 (ms)", [
        ["AWS/ApiGateway", "Latency", "ApiId", API, {"stat": "p50", "label": "Latency p50"}],
        ["AWS/ApiGateway", "Latency", "ApiId", API, {"stat": "p95", "label": "Latency p95"}],
        ["AWS/ApiGateway", "IntegrationLatency", "ApiId", API, {"stat": "p95", "label": "IntegrationLatency p95"}]],
        stat="p95", annotations={"horizontal": [{"label": "통합 제한 29초", "value": 29000}]}),
    # Lambda
    metric(0, 9, "Lambda 호출, 오류, 스로틀", [
        ["AWS/Lambda", "Invocations", "FunctionName", FN, {"label": "호출"}],
        ["AWS/Lambda", "Errors", "FunctionName", FN, {"label": "오류", "color": "#d62728"}],
        ["AWS/Lambda", "Throttles", "FunctionName", FN, {"label": "스로틀", "color": "#ff7f0e"}]]),
    metric(8, 9, "Lambda 실행 시간 (ms)", [
        ["AWS/Lambda", "Duration", "FunctionName", FN, {"stat": "Average", "label": "평균"}],
        ["AWS/Lambda", "Duration", "FunctionName", FN, {"stat": "p95", "label": "p95"}],
        ["AWS/Lambda", "Duration", "FunctionName", FN, {"stat": "Maximum", "label": "최대"}]],
        stat="Average", annotations={"horizontal": [{"label": "제한 시간 29초", "value": 29000}]}),
    metric(16, 9, "Lambda 동시 실행 수", [
        ["AWS/Lambda", "ConcurrentExecutions", "FunctionName", FN, {"label": "동시 실행(최대)"}]], stat="Maximum"),
    # Bedrock (임베딩 모델과 답변 모델이 ModelId 별로 나뉘어 보인다)
    metric(0, 15, "Bedrock 모델 호출 지연 (ms, 평균)",
           [search(1, "SEARCH('{AWS/Bedrock,ModelId} MetricName=\"InvocationLatency\"', 'Average', 60)")], stat="Average"),
    metric(8, 15, "Bedrock 호출 수, 스로틀, 오류",
           [search(2, "SEARCH('{AWS/Bedrock,ModelId} MetricName=\"Invocations\"', 'Sum', 60)"),
            search(3, "SEARCH('{AWS/Bedrock,ModelId} (MetricName=\"InvocationThrottles\" OR MetricName=\"InvocationClientErrors\" OR MetricName=\"InvocationServerErrors\")', 'Sum', 60)")]),
    metric(16, 15, "Bedrock 입력, 출력 토큰",
           [search(4, "SEARCH('{AWS/Bedrock,ModelId} (MetricName=\"InputTokenCount\" OR MetricName=\"OutputTokenCount\")', 'Sum', 60)")]),
    # DynamoDB 대화 로그
    metric(0, 21, "DynamoDB 대화 로그 PutItem 지연 (ms)", [
        ["AWS/DynamoDB", "SuccessfulRequestLatency", "TableName", TABLE, "Operation", "PutItem", {"label": "PutItem 평균"}]],
        stat="Average"),
    metric(8, 21, "DynamoDB 쓰기 용량, 오류", [
        ["AWS/DynamoDB", "ConsumedWriteCapacityUnits", "TableName", TABLE, {"label": "소비 WCU"}],
        ["AWS/DynamoDB", "ThrottledRequests", "TableName", TABLE, "Operation", "PutItem", {"label": "스로틀"}]]),
    logs(16, 21, "/chat 처리 결과 (Lambda 로그)",
         f"SOURCE '{LAMBDA_LOG}' | filter event = \"chat_ok\" or event = \"chat_error\" "
         "| stats count(*) as requests by event, stopReason", view="table", w=8),
    # Logs Insights
    logs(0, 27, "/chat 단계별 처리 시간 (ms, 5분 단위)",
         f"SOURCE '{LAMBDA_LOG}' | filter event = \"chat_ok\" and stopReason != \"no_documents\" "
         "| fields totalMs - retrieveMs as generateMs "
         "| stats avg(retrieveMs) as retrieve_avg, avg(generateMs) as generate_avg, pct(totalMs, 95) as total_p95 by bin(5m)",
         view="timeSeries"),
    logs(12, 27, "경로, 상태 코드별 요청 수 (액세스 로그)",
         f"SOURCE '{ACCESS_LOG}' | stats count(*) as requests, avg(responseLatency) as avg_ms, max(responseLatency) as max_ms "
         "by routeKey, status | sort requests desc"),
    logs(0, 33, "최근 /chat 요청 (Lambda 로그)",
         f"SOURCE '{LAMBDA_LOG}' | filter event = \"chat_ok\" "
         "| fields @timestamp, sessionId, totalMs, retrieveMs, sourceCount, citedCount, topScore, inputTokens, outputTokens "
         "| sort @timestamp desc | limit 25", w=24, h=7),
    logs(0, 40, "오류 응답 목록 (액세스 로그, 상태 400 이상)",
         f"SOURCE '{ACCESS_LOG}' | filter status >= 400 "
         "| fields @timestamp, routeKey, path, status, responseLatency, errorMessage, integrationError, ip "
         "| sort @timestamp desc | limit 40", w=24, h=7),
]
json.dump({"start": "-PT3H", "periodOverride": "inherit", "widgets": w}, open(sys.argv[1], "w"), ensure_ascii=False)
PY
aws cloudwatch put-dashboard --dashboard-name "$DASHBOARD_NAME" --dashboard-body "file://$DASH_FILE" \
  --query DashboardValidationMessages --output text
echo "[Dashboard] $DASHBOARD_NAME"

# 4) 참고 정보: 계정 Lambda 동시 실행 한도(동시 요청 시험 결과를 해석할 때 쓴다)
aws lambda get-account-settings --query \
  '{ConcurrentExecutions: AccountLimit.ConcurrentExecutions, UnreservedConcurrentExecutions: AccountLimit.UnreservedConcurrentExecutions}' \
  --output text | awk '{print "[Lambda] 계정 동시 실행 한도 " $1 ", 예약되지 않은 한도 " $2}'

save_state DASHBOARD_NAME "$DASHBOARD_NAME"
echo "== 모니터링 구성 완료"
echo "   대시보드: https://$REGION.console.aws.amazon.com/cloudwatch/home?region=$REGION#dashboards/dashboard/$DASHBOARD_NAME"
echo "   다음: python3 infra/traffic-test.py --context --upload"
