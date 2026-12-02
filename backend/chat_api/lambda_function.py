"""CNU 학사 길잡이 Chat API (3주차 RAG MVP)

HTTP API(payload v2.0)에서 호출하는 Lambda 함수다.

GET  /health : S3 문서 버킷, DynamoDB 대화 로그 테이블 접근을 확인하고 RAG 설정을 돌려준다.
POST /chat   : 질문으로 Bedrock 지식 기반을 검색(Retrieve)하고, 검색한 문서 조각만 근거로
               Claude(Converse API)가 답변을 만든다. 답변과 출처를 돌려주고 대화 로그에 저장한다.
"""
import base64
import json
import os
import re
import time
import uuid
from datetime import datetime, timedelta, timezone
from urllib.parse import unquote

import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError

DOCS_BUCKET = os.environ["DOCS_BUCKET"]
CHAT_TABLE = os.environ["CHAT_TABLE"]
KB_ID = os.environ.get("KB_ID", "")
MODEL_ID = os.environ.get("MODEL_ID", "")
TOP_K = int(os.environ.get("TOP_K", "5"))
MAX_ANSWER_TOKENS = int(os.environ.get("MAX_ANSWER_TOKENS", "1200"))
LOG_TTL_DAYS = int(os.environ.get("LOG_TTL_DAYS", "30"))
APP_VERSION = os.environ.get("APP_VERSION", "0.2.2")
MAX_QUESTION_LEN = 500
SNIPPET_LEN = 220

KST = timezone(timedelta(hours=9))

# API Gateway HTTP API의 통합 제한 시간이 30초라서 Bedrock 호출도 그 안에서 끝나도록 잡는다.
_bedrock_cfg = Config(connect_timeout=3, read_timeout=25, retries={"max_attempts": 2, "mode": "standard"})
s3 = boto3.client("s3")
table = boto3.resource("dynamodb").Table(CHAT_TABLE)
agent_rt = boto3.client("bedrock-agent-runtime", config=_bedrock_cfg)
bedrock_rt = boto3.client("bedrock-runtime", config=_bedrock_cfg)

SYSTEM_PROMPT = """너는 충남대학교 학사 안내 챗봇 'CNU 학사 길잡이'다.
규칙:
1. 사용자 메시지의 <documents> 안에 있는 충남대학교 학사 문서 내용만 근거로 한국어로 답한다.
2. 문서에 없는 내용은 추측하지 않는다. 그럴 때는 "제공된 학사 문서에서는 확인되지 않습니다"라고 말하고 소속 학과 사무실이나 학사 담당 부서에 확인하라고 안내한다.
3. 근거로 쓴 문서 번호를 해당 문장 끝에 [1], [2]처럼 붙인다. 없는 번호는 만들지 않는다.
4. 입학년도(학번), 학과, 학기에 따라 기준이 다르면 어떤 조건의 기준인지 함께 밝힌다.
5. 문서가 특정 학년도 기준이면 최신 기준은 공지로 다시 확인하라고 한 줄 덧붙인다.
6. 핵심을 먼저 말하고 5~8문장 안으로 답한다. 항목이 여러 개면 "- "로 시작하는 짧은 목록을 쓴다.
7. 화면이 단순한 텍스트라서 마크다운 제목(#), 표(|), 인용(>), 이모지는 쓰지 않는다. 강조가 꼭 필요할 때만 **굵게**를 쓴다."""

NO_DOC_ANSWER = (
    "질문과 관련된 내용을 학사 문서에서 찾지 못했습니다. "
    "질문을 조금 더 구체적으로 바꿔 보시거나 소속 학과 사무실에 문의해 주세요."
)


# 학생이 쓰는 말과 학사 문서의 용어가 달라 검색이 빗나가는 경우를 보완한다.
# 질문에 왼쪽 표현이 있으면 검색어 뒤에 문서 쪽 용어를 덧붙인다(답변 프롬프트의 질문은 그대로 둔다).
TERM_HINTS = [
    (re.compile(r"(최대|몇).{0,6}학점.{0,8}(수강|신청)|수강신청.{0,6}(학점|몇)"), "학기당 수강신청(이수) 기준학점 이수기준 학점"),
    (re.compile(r"재수강"), "재이수"),
    (re.compile(r"졸업.{0,6}학점"), "졸업학점 졸업이수학점"),
]


def expand_query(question):
    extras = [terms for pattern, terms in TERM_HINTS if pattern.search(question)]
    return question if not extras else f"{question} ({' '.join(extras)})"


class UpstreamError(Exception):
    """Bedrock 호출 실패를 단계(retrieve, generate)와 함께 전달한다."""

    def __init__(self, stage, code, message):
        super().__init__(f"{stage}: {code}: {message}")
        self.stage = stage
        self.code = code


def _response(status, body):
    return {
        "statusCode": status,
        "headers": {"Content-Type": "application/json; charset=utf-8"},
        "body": json.dumps(body, ensure_ascii=False),
    }


def _log(event, **fields):
    # CloudWatch Logs Insights에서 바로 걸러 볼 수 있도록 JSON 한 줄로 남긴다.
    print(json.dumps({"event": event, **fields}, ensure_ascii=False, default=str))


def _log_item(session_id, kind, question, answer, extra=None):
    now = datetime.now(KST)
    item = {
        "sessionId": session_id,
        # 같은 초에 두 번 저장돼도 겹치지 않도록 짧은 난수를 붙인다.
        "createdAt": f"{now.isoformat(timespec='milliseconds')}#{uuid.uuid4().hex[:6]}",
        "type": kind,
        "question": question,
        "answer": answer,
        "expiresAt": int((now + timedelta(days=LOG_TTL_DAYS)).timestamp()),
    }
    if extra:
        item.update(extra)
    return item


def _read_body(event):
    raw = event.get("body") or ""
    if event.get("isBase64Encoded"):
        raw = base64.b64decode(raw).decode("utf-8")
    return json.loads(raw or "{}")


def _meta_value(value):
    # 지식 기반 메타데이터 값은 문자열, 숫자, 목록이 섞여 온다.
    if isinstance(value, list):
        return value[0] if value else None
    return value


def _source_from_result(index, result):
    meta = result.get("metadata") or {}
    uri = ((result.get("location") or {}).get("s3Location") or {}).get("uri", "")
    file_name = unquote(uri.rsplit("/", 1)[-1]) if uri else ""
    page = _meta_value(meta.get("x-amz-bedrock-kb-document-page-number"))
    text = ((result.get("content") or {}).get("text") or "").strip()
    snippet = " ".join(text.split())
    if len(snippet) > SNIPPET_LEN:
        snippet = snippet[:SNIPPET_LEN].rstrip() + "…"
    return {
        "index": index,
        "title": _meta_value(meta.get("title")) or file_name,
        "category": _meta_value(meta.get("category")) or "",
        "page": int(page) if isinstance(page, (int, float)) else None,
        "score": round(float(result.get("score") or 0.0), 4),
        "url": _meta_value(meta.get("source_url")) or "",
        "s3Uri": uri,
        "snippet": snippet,
        "text": text,
    }


def retrieve(question):
    try:
        resp = agent_rt.retrieve(
            knowledgeBaseId=KB_ID,
            retrievalQuery={"text": expand_query(question)},
            retrievalConfiguration={"vectorSearchConfiguration": {"numberOfResults": TOP_K}},
        )
    except ClientError as exc:
        err = exc.response.get("Error", {})
        raise UpstreamError("retrieve", err.get("Code", "ClientError"), err.get("Message", "")) from exc
    except BotoCoreError as exc:
        raise UpstreamError("retrieve", type(exc).__name__, str(exc)) from exc
    results = [r for r in resp.get("retrievalResults", []) if (r.get("content") or {}).get("text")]
    return [_source_from_result(i, r) for i, r in enumerate(results, start=1)]


def _build_prompt(question, sources):
    docs = []
    for s in sources:
        page = f" p.{s['page']}" if s["page"] else ""
        docs.append(f'<document index="{s["index"]}" title="{s["title"]}{page}">\n{s["text"]}\n</document>')
    return "<documents>\n" + "\n".join(docs) + "\n</documents>\n\n질문: " + question


CITATION = re.compile(r"\[(\d{1,2})\]")


def cited_sources(answer, sources):
    """답변 본문에서 [n]으로 인용한 출처만 남긴다. 인용이 없으면(문서에 없는 질문) 빈 목록이다."""
    cited = {int(n) for n in CITATION.findall(answer)}
    return [s for s in sources if s["index"] in cited]


def generate(question, sources):
    try:
        resp = bedrock_rt.converse(
            modelId=MODEL_ID,
            system=[{"text": SYSTEM_PROMPT}],
            messages=[{"role": "user", "content": [{"text": _build_prompt(question, sources)}]}],
            inferenceConfig={"maxTokens": MAX_ANSWER_TOKENS, "temperature": 0.2},
        )
    except ClientError as exc:
        err = exc.response.get("Error", {})
        raise UpstreamError("generate", err.get("Code", "ClientError"), err.get("Message", "")) from exc
    except BotoCoreError as exc:
        raise UpstreamError("generate", type(exc).__name__, str(exc)) from exc
    blocks = (resp.get("output") or {}).get("message", {}).get("content", [])
    answer = "".join(b.get("text", "") for b in blocks).strip()
    return answer, resp.get("usage", {}), resp.get("stopReason", "")


def health(_event):
    checks = {}

    try:
        resp = s3.list_objects_v2(Bucket=DOCS_BUCKET, Prefix="raw/", MaxKeys=50)
        checks["s3_docs_bucket"] = {
            "ok": True,
            "bucket": DOCS_BUCKET,
            "objectCount": resp.get("KeyCount", 0),
            "objects": [o["Key"] for o in resp.get("Contents", [])],
        }
    except Exception as exc:  # 권한 문제 등은 이름만 돌려준다
        checks["s3_docs_bucket"] = {"ok": False, "error": type(exc).__name__}

    try:
        item = _log_item("health-check", "health", "GET /health", "ok")
        table.put_item(Item=item)
        checks["dynamodb_chat_logs"] = {
            "ok": True,
            "table": CHAT_TABLE,
            "writtenKey": {"sessionId": item["sessionId"], "createdAt": item["createdAt"]},
        }
    except Exception as exc:
        checks["dynamodb_chat_logs"] = {"ok": False, "error": type(exc).__name__}

    checks["rag_config"] = {"ok": bool(KB_ID and MODEL_ID), "knowledgeBaseId": KB_ID, "modelId": MODEL_ID, "topK": TOP_K}

    ok = all(c["ok"] for c in checks.values())
    return _response(
        200 if ok else 503,
        {
            "service": "cnu-academic-guide",
            "version": APP_VERSION,
            "status": "ok" if ok else "degraded",
            "region": os.environ.get("AWS_REGION", ""),
            "time": datetime.now(KST).isoformat(timespec="seconds"),
            "checks": checks,
        },
    )


def chat(event):
    try:
        body = _read_body(event)
    except (ValueError, UnicodeDecodeError):
        return _response(400, {"error": "요청 본문은 JSON 형식이어야 합니다."})
    if not isinstance(body, dict):
        return _response(400, {"error": "요청 본문은 JSON 객체여야 합니다."})

    question = str(body.get("question") or "").strip()
    if not question:
        return _response(400, {"error": "question 값이 비어 있습니다."})
    if len(question) > MAX_QUESTION_LEN:
        return _response(400, {"error": f"질문은 {MAX_QUESTION_LEN}자 이하로 입력해 주세요."})
    if not (KB_ID and MODEL_ID):
        return _response(503, {"error": "지식 기반 설정(KB_ID, MODEL_ID)이 비어 있습니다."})

    session_id = str(body.get("sessionId") or uuid.uuid4())[:64]
    request_id = (event.get("requestContext") or {}).get("requestId", "")
    started = time.monotonic()
    try:
        sources = retrieve(question)
        retrieve_ms = int((time.monotonic() - started) * 1000)
        if sources:
            answer, usage, stop_reason = generate(question, sources)
        else:
            answer, usage, stop_reason = NO_DOC_ANSWER, {}, "no_documents"
    except UpstreamError as exc:
        _log("chat_error", requestId=request_id, stage=exc.stage, code=exc.code, detail=str(exc))
        return _response(502, {"error": "답변을 만드는 중 오류가 났습니다. 잠시 후 다시 시도해 주세요.",
                               "stage": exc.stage, "code": exc.code, "requestId": request_id})
    total_ms = int((time.monotonic() - started) * 1000)

    shown = cited_sources(answer, sources)
    public_sources = [{k: v for k, v in s.items() if k != "text"} for s in shown]
    item = _log_item(session_id, "chat", question, answer, {
        "sources": [f"[{s['index']}] {s['title']}" + (f" p.{s['page']}" if s["page"] else "") for s in shown],
        "retrievedCount": len(sources),
        "latencyMs": total_ms,
        "modelId": MODEL_ID,
    })
    table.put_item(Item=item)
    _log("chat_ok", requestId=request_id, sessionId=session_id, retrieveMs=retrieve_ms, totalMs=total_ms,
         sourceCount=len(sources), citedCount=len(shown), topScore=sources[0]["score"] if sources else None,
         inputTokens=usage.get("inputTokens"), outputTokens=usage.get("outputTokens"), stopReason=stop_reason)

    return _response(
        200,
        {
            "sessionId": session_id,
            "question": question,
            "answer": answer,
            "sources": public_sources,
            "latencyMs": total_ms,
            "loggedAt": item["createdAt"],
        },
    )


ROUTES = {
    "GET /health": health,
    "POST /chat": chat,
}


def lambda_handler(event, _context):
    route = event.get("routeKey", "")
    handler = ROUTES.get(route)
    if handler is None:
        return _response(404, {"error": f"지원하지 않는 경로입니다: {route}"})
    return handler(event)
