# CNU 학사 길잡이 (cnu-academic-guide)

충남대학교 학사, 수강신청, 졸업요건을 학사 문서 근거와 함께 안내하는 RAG 챗봇 프로젝트다.
클라우드 아키텍처 수업 실습 과제로 진행하며, 주차별로 AWS 환경을 쌓아 간다.

- 1주차: 서비스 기획과 아키텍처 설계 ([docs/architecture.md](docs/architecture.md))
- 2주차: AWS 실행 환경, 저장소, 접근 권한 구성과 테스트 API 배포
- 3주차: RAG MVP 구현 (지식 기반 검색, 답변 생성, 출처 표시 웹 화면) 및 디버깅
- 4주차: 서비스 모니터링(CloudWatch 대시보드, API 액세스 로그, 알람)과 트래픽 시험, 운영 결과 분석 (현재)

## 동작 흐름

```
브라우저 ── HTTPS ──> CloudFront(OAC) ──> S3 웹 버킷 (index.html, config.js)
   │
   └─ POST /chat ──> API Gateway HTTP API ──> Lambda cnu-guide-chat-api
                                               ├─ 1. Retrieve ──> Bedrock 지식 기반 ──> S3 Vectors 인덱스
                                               │                     (Titan Text Embeddings V2, 1024차원)
                                               ├─ 2. Converse ──> Claude (검색한 문서 조각만 근거로 답변)
                                               └─ 3. PutItem ──> DynamoDB 대화 로그 (질문, 답변, 출처, 지연 시간)
S3 문서 버킷 raw/ (학사 PDF + metadata.json) ── 동기화 ──> 지식 기반 (300토큰 청크, 겹침 20%)
```

## 폴더 구조

```
backend/chat_api/lambda_function.py   Chat API Lambda (GET /health, POST /chat: Retrieve + Converse)
web/index.html                        질문 입력, 답변, 출처 확인 화면 (정적 파일 하나)
docs/sources.tsv                      지식 기반에 넣는 학사 문서 목록 (원문 주소, 제목, 분류)
infra/config.env                      리소스 이름, 리전, 모델 설정
infra/setup-env.sh                    [2주차] S3 문서 버킷, DynamoDB, Lambda 실행 역할, 로그 그룹
infra/fetch-docs.sh                   [3주차] 학사 문서를 내려받아 S3 raw/ 에 메타데이터와 함께 업로드
infra/setup-kb.sh                     [3주차] S3 Vectors 인덱스, 지식 기반, 데이터 소스 생성과 동기화
infra/check-models.sh                 [3주차] 리전에서 쓸 수 있는 Claude 추론 프로필 확인, 호출 시험
infra/deploy-api.sh                   Lambda 배포(RAG 권한, 환경 변수), API Gateway 연결
infra/deploy-web.sh                   [3주차] 웹 버킷, CloudFront(OAC) 배포, API CORS 제한
infra/smoke-test.sh                   대표 질문으로 API 확인
infra/setup-monitoring.sh             [4주차] API 액세스 로그, 알람 4개, CloudWatch 대시보드
infra/traffic-test.py                 [4주차] 질문 세트, 동시 요청, 잘못된 요청, 순간 몰림 트래픽 시험
tests/eval/questions.json             [4주차] 답변 품질 점검용 질문 세트 16개
infra/cleanup.sh                      2~4주차 리소스 전체 삭제
infra/policies/                       IAM 신뢰 정책, 최소 권한 인라인 정책
tests/                                Lambda 단위 테스트 (AWS 접속 없이 실행)
```

## AWS 리소스 (ap-northeast-2)

| 주차 | 리소스 | 이름 | 설정 |
| --- | --- | --- | --- |
| 2 | S3 | cnu-guide-docs-<계정ID> | 퍼블릭 차단, SSE-S3, 버전 관리, raw/ 아래 학사 문서 |
| 2 | DynamoDB | CnuGuide-ChatLogs | PK sessionId, SK createdAt, 온디맨드, TTL expiresAt(30일) |
| 2 | IAM 역할 | CnuGuide-ChatApiRole | 문서 버킷 읽기, 테이블 쓰기, 자기 로그 그룹, (3주차) 지식 기반 검색과 답변 모델 호출 |
| 2 | Lambda | cnu-guide-chat-api | Python 3.12, arm64, 256MB, 29초 |
| 2 | API Gateway | cnu-guide-api (HTTP API) | GET /health, POST /chat, CORS(웹 주소만), 초당 10건 스로틀 |
| 2 | CloudWatch Logs | /aws/lambda/cnu-guide-chat-api | 14일 보존, 요청마다 JSON 한 줄 기록 |
| 3 | S3 Vectors | cnu-guide-vectors-<계정ID> / cnu-guide-index | 1024차원, cosine, float32 |
| 3 | Bedrock 지식 기반 | cnu-guide-kb | Titan Text Embeddings V2, 데이터 소스 raw/, 고정 300토큰 청크 |
| 3 | IAM 역할 | CnuGuide-KbRole | 임베딩 모델 호출, raw/ 읽기, 벡터 인덱스 쓰기만 허용 |
| 3 | S3 | cnu-guide-web-<계정ID> | 퍼블릭 차단, CloudFront OAC 읽기만 허용 |
| 3 | CloudFront | 설명 cnu-guide-web | HTTPS 리디렉션, CachingOptimized, 기본 루트 index.html |
| 4 | CloudWatch Logs | /aws/apigateway/cnu-guide-api | HTTP API 액세스 로그(JSON), 14일 보존 |
| 4 | CloudWatch 알람 | CnuGuide-Api-5xx, Api-4xx-High, Lambda-Errors, Lambda-Duration-p95 | 5분 단위, 알림 대상 없음 |
| 4 | CloudWatch 대시보드 | CnuGuide-Operations | API, Lambda, Bedrock, DynamoDB 지표와 Logs Insights 표 |

## 배포 방법 (AWS CloudShell)

```bash
git clone https://github.com/Solquick24/cnu-academic-guide.git
cd cnu-academic-guide
chmod +x infra/*.sh
./infra/setup-env.sh      # 2주차 환경 (이미 있으면 건너뜀)
./infra/fetch-docs.sh     # 학사 문서 업로드
./infra/setup-kb.sh       # 지식 기반 생성, 동기화
./infra/check-models.sh   # 답변 모델 확인 후 config.env 의 MODEL_ID 설정
./infra/deploy-api.sh
./infra/deploy-web.sh
./infra/smoke-test.sh
./infra/setup-monitoring.sh                      # 4주차 모니터링
python3 infra/traffic-test.py --context --upload # 4주차 트래픽 시험
```

## API

```bash
curl -X POST https://<api-id>.execute-api.ap-northeast-2.amazonaws.com/chat \
  -H 'Content-Type: application/json' \
  -d '{"sessionId":"demo","question":"졸업하려면 몇 학점을 들어야 하나요?"}'
```

응답에는 answer(본문 속 [n]은 출처 번호), sources(제목, 쪽, 관련도, 발췌, 원문 주소), latencyMs가 들어 있다.
검색 결과가 없으면 모델을 부르지 않고 안내 문구를 돌려주고, Bedrock 호출이 실패하면 502와 실패 단계(retrieve, generate)를 돌려준다.

## 로컬 테스트

```bash
pip install boto3 pytest
python -m pytest -q
```

## 지식 기반 문서

| 문서 | 분류 | 원문 |
| --- | --- | --- |
| 2021학년도 충남대학교 교육과정 해설 | 졸업요건·교육과정 | plus.cnu.ac.kr 교육과정 자료 |
| 2023학년도 제2학기 수강신청 기본 계획 | 수강신청·재이수 | plus.cnu.ac.kr 학사 공지 첨부 |

원문 PDF는 학교 자료라 저장소에 넣지 않고 fetch-docs.sh가 원문 주소에서 받아 올린다. 문서를 추가할 때는 docs/sources.tsv에 한 줄 넣고 fetch-docs.sh, setup-kb.sh를 다시 실행한다.
