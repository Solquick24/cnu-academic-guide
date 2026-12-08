# CNU 학사 길잡이 아키텍처

충남대학교 학사, 장학, 졸업요건 안내 RAG 챗봇이다. 1주차 기획서에서 잡은 전체 구조와 주차별 구현 범위를 정리한다.

## 전체 구조 (1주차 기획)

| 영역 | 서비스 | 역할 |
| --- | --- | --- |
| 웹 | CloudFront(OAC) + S3, AWS WAF | 채팅 화면 정적 호스팅과 요청 필터링 |
| API | API Gateway + Lambda(Chat API) | 질문 접수, 검색과 답변 생성 호출 |
| 검색 | Bedrock 지식 기반, Titan Text Embeddings V2, S3 Vectors | 학사 문서 청크(300토큰, 겹침 20%) 임베딩과 검색 |
| 생성 | Claude Sonnet 5 (서울 리전 내 추론) | 검색한 근거로 답변 생성 |
| 데이터 | S3 문서 버킷, DynamoDB 대화 로그 | 원문 문서 보관, 질문과 답변 기록 |
| 수집 | EventBridge Scheduler + 수집 Lambda | 학사 공지 주기 수집 |
| 운영 | IAM, CloudWatch Logs, CloudTrail | 권한, 로그, 감사 |

## 2주차 구현 범위

```
사용자(curl, 브라우저)
   |
   v
API Gateway HTTP API (cnu-guide-api, $default 스테이지)
   |  GET /health, POST /chat
   v
Lambda cnu-guide-chat-api (Python 3.12, arm64)
   |-- s3:ListBucket, s3:GetObject --> S3 cnu-guide-docs-<계정ID> (raw/ 문서)
   |-- dynamodb:PutItem/GetItem/Query --> DynamoDB CnuGuide-ChatLogs
   '-- logs --> CloudWatch Logs /aws/lambda/cnu-guide-chat-api (14일 보존)
```

- 실행 역할 CnuGuide-ChatApiRole에는 위 버킷, 테이블, 로그 그룹에만 권한을 줬다.
- /chat은 아직 고정된 임시 답변을 돌려주고 질문을 대화 로그에 저장한다.

## 3주차 구현 범위 (RAG MVP)

```
브라우저 -- HTTPS --> CloudFront (OAC) --> S3 cnu-guide-web-<계정ID> (index.html, config.js)
   |
   '-- POST /chat (CORS: CloudFront 주소만) --> API Gateway HTTP API (통합 제한 29초)
                                                  |
                                                  v
                                     Lambda cnu-guide-chat-api (256MB, 29초)
                                       1) bedrock:Retrieve  --> 지식 기반 cnu-guide-kb (상위 5개 청크)
                                       2) bedrock:InvokeModel (Converse) --> Claude 추론 프로필
                                       3) dynamodb:PutItem  --> CnuGuide-ChatLogs (질문, 답변, 출처, 지연 시간)

S3 cnu-guide-docs-<계정ID>/raw/*.pdf + *.metadata.json
   '-- 동기화(수집 작업) --> Titan Text Embeddings V2 (1024차원) --> S3 Vectors cnu-guide-index (cosine)
```

- 검색과 생성을 나눠서(Retrieve 후 Converse) 호출한다. 검색 결과를 그대로 출처 목록으로 돌려줄 수 있고, 실패했을 때 어느 단계인지 바로 알 수 있다.
- 답변 프롬프트는 검색한 문서 조각 안에서만 답하고, 근거 문서 번호를 [n]으로 붙이고, 문서에 없으면 모른다고 하게 했다.
- 검색 결과가 없으면 모델을 부르지 않는다.
- 지식 기반 역할(CnuGuide-KbRole)은 임베딩 모델 호출, raw/ 읽기, 이 인덱스 쓰기만 할 수 있다. Chat API 역할에는 이 지식 기반 검색과 지정한 추론 프로필 호출만 더했다.

## 4주차 구현 범위 (모니터링과 운영 점검)

```
사용자 / traffic-test.py
   |
   v
API Gateway HTTP API --(액세스 로그 JSON)--> CloudWatch Logs /aws/apigateway/cnu-guide-api
   |   지표: Count, 4xx, 5xx, Latency, IntegrationLatency
   v
Lambda cnu-guide-chat-api --(chat_ok, chat_error JSON 로그)--> CloudWatch Logs /aws/lambda/cnu-guide-chat-api
   |   지표: Invocations, Errors, Throttles, Duration, ConcurrentExecutions
   |-- Bedrock Retrieve (임베딩) / Converse (답변)   지표: AWS/Bedrock ModelId별 호출 수, 지연, 토큰, 스로틀
   '-- DynamoDB PutItem                              지표: SuccessfulRequestLatency, ConsumedWriteCapacityUnits

CloudWatch 대시보드 CnuGuide-Operations : 위 지표 + Logs Insights 표(단계별 처리 시간, 상태 코드별 요청 수, 오류 목록)
CloudWatch 알람 4개 : API 5xx, API 4xx 급증, Lambda 오류, Lambda 실행 시간 p95 20초 초과
```

- 액세스 로그의 status와 responseLatency는 숫자로 남겨 Logs Insights에서 바로 비교, 집계한다.
- 알람은 알림 대상 없이 상태만 본다. 실제 운영에서는 SNS 주제(메일)를 연결한다.
- traffic-test.py는 질문 세트, 동시 요청, 잘못된 요청, 순간 몰림(스로틀 확인) 네 단계로 요청을 보내고, 결과를 문서 버킷 ops/ 아래에 남긴다(지식 기반은 raw/만 읽는다).

### 4주차 운영 시험 결과 (2026-12-08)

- /chat 27건 모두 200, 처리 시간 p50 3.7초, p95 4.7초. 그중 약 90%가 답변 생성(Bedrock), 검색은 평균 0.35초.
- GET /health 40건을 한꺼번에 보내자 25건이 503(Lambda 스로틀)이었다. 계정 Lambda 동시 실행 한도가 10이라 API 스로틀(10/20)보다 먼저 걸렸다.
- 없는 경로의 404는 API 지표와 액세스 로그 어디에도 남지 않았다.
- 질문 16개 중 정확 9, 부분 오류 2(표 청크 오독, 입학년도 조건 오적용), 거절 5(그중 3개는 문서 밖 기관명이나 엉뚱한 출처를 덧붙임).

## 다음 주차에 붙일 것

- Lambda 동시 실행 한도 상향 요청, /chat 예약 동시성, API 스로틀을 Lambda 한도 아래로 조정, 웹 화면 재시도
- 표가 있는 PDF의 파싱과 청킹 개선, 조건 인용과 문서 밖 정보 금지 프롬프트 규칙, 검색 점수 하한(0.66 미만이면 모델 호출 생략)
- 장학 공지, 학과별 교육과정, 최신 학기 수강신청 계획 등 문서 추가와 EventBridge Scheduler 수집 Lambda
- WAF 연결, $default 라우트로 404 기록, 알람 SNS 메일 알림
