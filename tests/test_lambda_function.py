"""lambda_function 단위 테스트 (AWS에 접속하지 않고 S3, DynamoDB, Bedrock 호출을 가짜 객체로 바꾼다)

실행: python -m pytest -q
"""
import importlib
import json
import os
import sys
from unittest import mock

import pytest
from botocore.exceptions import ClientError

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "backend", "chat_api"))

os.environ.setdefault("AWS_DEFAULT_REGION", "ap-northeast-2")
os.environ.setdefault("DOCS_BUCKET", "test-docs-bucket")
os.environ.setdefault("CHAT_TABLE", "test-chat-table")
os.environ.setdefault("KB_ID", "KBTEST1234")
os.environ.setdefault("MODEL_ID", "apac.anthropic.test-model-v1:0")

RETRIEVAL = {
    "retrievalResults": [
        {
            "content": {"text": "학사학위과정 졸업에 필요한 학점은 130학점을 원칙으로 한다."},
            "location": {"s3Location": {"uri": "s3://test-docs-bucket/raw/curriculum/2021-curriculum-guide.pdf"}},
            "metadata": {
                "title": "2021학년도 교육과정 해설",
                "category": "졸업요건",
                "source_url": "https://plus.cnu.ac.kr/Upl/hub/academic/2021_book.pdf",
                "x-amz-bedrock-kb-document-page-number": 3.0,
            },
            "score": 0.61234,
        },
        {"content": {"text": ""}, "location": {}, "metadata": {}, "score": 0.1},
    ]
}

CONVERSE = {
    "output": {"message": {"role": "assistant", "content": [{"text": "졸업에는 130학점이 필요합니다 [1]."}]}},
    "usage": {"inputTokens": 500, "outputTokens": 40},
    "stopReason": "end_turn",
}


@pytest.fixture()
def fn():
    module = importlib.import_module("lambda_function")
    module.s3 = mock.Mock()
    module.table = mock.Mock()
    module.agent_rt = mock.Mock()
    module.bedrock_rt = mock.Mock()
    module.s3.list_objects_v2.return_value = {
        "KeyCount": 1,
        "Contents": [{"Key": "raw/curriculum/2021-curriculum-guide.pdf"}],
    }
    module.agent_rt.retrieve.return_value = RETRIEVAL
    module.bedrock_rt.converse.return_value = CONVERSE
    return module


def call(fn, route, body=None):
    event = {"routeKey": route, "requestContext": {"requestId": "req-1"}}
    if body is not None:
        event["body"] = body if isinstance(body, str) else json.dumps(body)
    resp = fn.lambda_handler(event, None)
    return resp["statusCode"], json.loads(resp["body"])


def test_health_ok(fn):
    status, body = call(fn, "GET /health")
    assert status == 200
    assert body["status"] == "ok"
    assert body["checks"]["s3_docs_bucket"]["objectCount"] == 1
    assert body["checks"]["rag_config"]["knowledgeBaseId"] == "KBTEST1234"
    fn.table.put_item.assert_called_once()


def test_health_reports_failure(fn):
    fn.s3.list_objects_v2.side_effect = PermissionError("denied")
    status, body = call(fn, "GET /health")
    assert status == 503
    assert body["status"] == "degraded"
    assert body["checks"]["s3_docs_bucket"] == {"ok": False, "error": "PermissionError"}


def test_chat_rag_answer_with_sources(fn):
    status, body = call(fn, "POST /chat", {"question": "졸업 학점이 몇 학점인가요?", "sessionId": "s-1"})
    assert status == 200
    assert body["answer"].startswith("졸업에는 130학점")
    # 빈 조각은 빼고, 원문 전체(text)는 응답에 싣지 않는다
    assert len(body["sources"]) == 1
    src = body["sources"][0]
    assert src["index"] == 1 and src["page"] == 3 and src["score"] == 0.6123
    assert src["title"] == "2021학년도 교육과정 해설"
    assert "text" not in src
    kwargs = fn.agent_rt.retrieve.call_args.kwargs
    assert kwargs["knowledgeBaseId"] == "KBTEST1234"
    prompt = fn.bedrock_rt.converse.call_args.kwargs["messages"][0]["content"][0]["text"]
    assert '<document index="1" title="2021학년도 교육과정 해설 p.3">' in prompt
    assert prompt.endswith("질문: 졸업 학점이 몇 학점인가요?")
    item = fn.table.put_item.call_args.kwargs["Item"]
    assert item["sessionId"] == "s-1"
    assert item["sources"] == ["[1] 2021학년도 교육과정 해설 p.3"]
    assert item["expiresAt"] > 0


def test_chat_hides_uncited_sources(fn):
    # 문서에 없는 질문이면 모델이 출처 번호를 달지 않으므로 출처 목록도 비운다
    fn.bedrock_rt.converse.return_value = {
        "output": {"message": {"content": [{"text": "제공된 학사 문서에서는 확인되지 않습니다."}]}},
        "usage": {}, "stopReason": "end_turn"}
    status, body = call(fn, "POST /chat", {"question": "학식 메뉴 알려줘"})
    assert status == 200
    assert body["sources"] == []
    item = fn.table.put_item.call_args.kwargs["Item"]
    assert item["sources"] == [] and item["retrievedCount"] == 1


def test_chat_without_documents_skips_model(fn):
    fn.agent_rt.retrieve.return_value = {"retrievalResults": []}
    status, body = call(fn, "POST /chat", {"question": "학식 메뉴 알려줘"})
    assert status == 200
    assert body["sources"] == []
    assert "찾지 못했습니다" in body["answer"]
    fn.bedrock_rt.converse.assert_not_called()


def test_chat_bedrock_error_returns_502(fn):
    fn.bedrock_rt.converse.side_effect = ClientError(
        {"Error": {"Code": "AccessDeniedException", "Message": "not authorized"}}, "Converse")
    status, body = call(fn, "POST /chat", {"question": "장학금 기준 알려줘"})
    assert status == 502
    assert body["stage"] == "generate" and body["code"] == "AccessDeniedException"
    fn.table.put_item.assert_not_called()


@pytest.mark.parametrize(
    "body",
    ["{not json", json.dumps(["list"]), json.dumps({"question": "   "}), json.dumps({"question": "가" * 501})],
)
def test_chat_rejects_bad_input(fn, body):
    status, _ = call(fn, "POST /chat", body)
    assert status == 400
    fn.table.put_item.assert_not_called()
    fn.agent_rt.retrieve.assert_not_called()


def test_expand_query_adds_document_terms(fn):
    q = fn.expand_query("한 학기에 최대 몇 학점까지 수강신청할 수 있나요?")
    assert "기준학점" in q and q.startswith("한 학기에")
    assert "재이수" in fn.expand_query("재수강은 어떤 성적부터 하나요?")
    assert fn.expand_query("학식 메뉴 알려줘") == "학식 메뉴 알려줘"
    call(fn, "POST /chat", {"question": "재수강 기준 알려줘"})
    assert "재이수" in fn.agent_rt.retrieve.call_args.kwargs["retrievalQuery"]["text"]


def test_unknown_route(fn):
    status, _ = call(fn, "DELETE /chat")
    assert status == 404
