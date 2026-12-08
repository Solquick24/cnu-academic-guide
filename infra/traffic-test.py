#!/usr/bin/env python3
"""[4주차] 운영 점검용 트래픽 시험

배포한 Chat API에 네 가지 요청을 보내고 응답 상태와 지연 시간을 모은다.
  A. 질문 세트(tests/eval/questions.json)를 차례로 질문 (답변 품질 검토용)
  B. 대표 질문 5개를 동시에 2번 질문 (동시 요청에서의 지연 변화)
  C. 잘못된 요청 (빈 질문, 너무 긴 질문, JSON 아님, 없는 경로)
  D. GET /health 40건을 한꺼번에 보내 스로틀(초당 10건, 버스트 20건) 동작 확인

사용: python3 infra/traffic-test.py [--phases ABCD] [--context] [--upload]
  --context  질문마다 지식 기반 검색 결과(모델에 넘어간 상위 문서 조각 원문)를 함께 저장한다. boto3 필요.
  --upload   결과 파일을 문서 버킷 ops/ 아래에 올리고 1시간짜리 확인 주소를 찍는다.
표준 라이브러리만 쓰므로 CloudShell에서 그대로 돌아간다.
"""
import argparse
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KST = timezone(timedelta(hours=9))
RUN_ID = datetime.now(KST).strftime("%Y%m%d-%H%M%S")


def load_state():
    state = {}
    path = os.path.join(ROOT, ".state.env")
    if os.path.exists(path):
        for line in open(path, encoding="utf-8"):
            if "=" in line:
                key, value = line.strip().split("=", 1)
                state[key] = value.strip('"')
    return state


def call(api, method, path, body=None, raw=None, timeout=40):
    data = raw if raw is not None else (json.dumps(body, ensure_ascii=False).encode() if body is not None else None)
    req = urllib.request.Request(api + path, data=data, method=method,
                                 headers={"Content-Type": "application/json", "User-Agent": f"cnu-guide-traffic-test/{RUN_ID}"})
    started = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status, text = resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as exc:
        status, text = exc.code, exc.read().decode("utf-8", "replace")
    except Exception as exc:  # 시간 초과, 연결 끊김
        status, text = 0, f"{type(exc).__name__}: {exc}"
    client_ms = int((time.monotonic() - started) * 1000)
    try:
        payload = json.loads(text)
    except ValueError:
        payload = {"raw": text[:300]}
    return {"status": status, "clientMs": client_ms, "body": payload}


def ask(api, session, question):
    r = call(api, "POST", "/chat", {"sessionId": session, "question": question})
    b = r["body"]
    return {
        "status": r["status"], "clientMs": r["clientMs"], "serverMs": b.get("latencyMs"),
        "answer": b.get("answer"), "error": b.get("error") or b.get("message") or b.get("raw"),
        "stage": b.get("stage"), "code": b.get("code"),
        "sources": [{k: s.get(k) for k in ("index", "title", "page", "score", "snippet")} for s in b.get("sources", [])],
    }


class ContextDumper:
    """Lambda와 같은 검색어(expand_query)로 지식 기반을 검색해 모델이 본 문서 조각을 그대로 저장한다."""

    def __init__(self, kb_id, region):
        os.environ.setdefault("AWS_DEFAULT_REGION", region)
        for key in ("DOCS_BUCKET", "CHAT_TABLE"):
            os.environ.setdefault(key, "unused")
        sys.path.insert(0, os.path.join(ROOT, "backend", "chat_api"))
        import boto3  # CloudShell에는 기본 설치돼 있다
        import lambda_function
        self.expand = lambda_function.expand_query
        self.client = boto3.client("bedrock-agent-runtime", region_name=region)
        self.kb_id = kb_id

    def __call__(self, question):
        resp = self.client.retrieve(
            knowledgeBaseId=self.kb_id, retrievalQuery={"text": self.expand(question)},
            retrievalConfiguration={"vectorSearchConfiguration": {"numberOfResults": 5}})
        out = []
        for i, r in enumerate(resp.get("retrievalResults", []), start=1):
            meta = r.get("metadata") or {}
            page = meta.get("x-amz-bedrock-kb-document-page-number")
            out.append({"index": i, "score": round(r.get("score", 0), 4), "title": meta.get("title"),
                        "page": int(page) if isinstance(page, (int, float)) else None,
                        "text": " ".join((r.get("content") or {}).get("text", "").split())})
        return out


def pct(values, p):
    values = sorted(v for v in values if v is not None)
    if not values:
        return None
    k = max(0, min(len(values) - 1, round(p / 100 * len(values) + 0.5) - 1))
    return values[k]


def summarize(name, rows):
    counts = {}
    for r in rows:
        counts[r["status"]] = counts.get(r["status"], 0) + 1
    ms = [r["clientMs"] for r in rows]
    line = (f"[{name}] {len(rows)}건, 상태 {dict(sorted(counts.items()))}, "
            f"클라이언트 지연 p50 {pct(ms, 50)}ms / p95 {pct(ms, 95)}ms / 최대 {max(ms) if ms else None}ms")
    server = [r.get("serverMs") for r in rows if r.get("serverMs")]
    if server:
        line += f", 서버 처리 평균 {int(sum(server) / len(server))}ms"
    print(line)
    return {"phase": name, "count": len(rows), "status": counts, "p50": pct(ms, 50), "p95": pct(ms, 95),
            "max": max(ms) if ms else None, "serverAvg": int(sum(server) / len(server)) if server else None}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--api", help="API 주소 (기본: .state.env 의 API_URL)")
    parser.add_argument("--phases", default="ABCD")
    parser.add_argument("--context", action="store_true")
    parser.add_argument("--upload", action="store_true")
    args = parser.parse_args()

    state = load_state()
    api = (args.api or state.get("API_URL") or open(os.path.join(ROOT, ".api-endpoint")).read()).strip().rstrip("/")
    questions = json.load(open(os.path.join(ROOT, "tests", "eval", "questions.json"), encoding="utf-8"))
    dumper = ContextDumper(state["KB_ID"], os.environ.get("REGION", "ap-northeast-2")) if args.context else None
    print(f"== 트래픽 시험 {RUN_ID} -> {api}")

    records, summary = [], []

    def keep(phase, rows):
        for r in rows:
            r["phase"] = phase
        records.extend(rows)
        summary.append(summarize(phase, rows))

    if "A" in args.phases:
        rows = []
        for q in questions:
            r = {"id": q["id"], "category": q["category"], "question": q["question"],
                 **ask(api, f"ops-eval-{RUN_ID}", q["question"])}
            if dumper:
                r["context"] = dumper(q["question"])
            cited = ",".join(str(s["index"]) for s in r["sources"])
            print(f"  {q['id']} {r['status']} {r['clientMs']:>6}ms 인용[{cited}] {q['question']}")
            rows.append(r)
        keep("A-질문세트", rows)
        time.sleep(5)

    if "B" in args.phases:
        picks = [q["question"] for q in questions[:8:2]] + [questions[5]["question"]]
        with ThreadPoolExecutor(max_workers=len(picks)) as pool:
            rows = []
            for rnd in (1, 2):
                futures = [pool.submit(ask, api, f"ops-concurrent-{RUN_ID}", q) for q in picks]
                rows += [{"round": rnd, "question": q, **f.result()} for q, f in zip(picks, futures)]
        keep("B-동시요청", rows)
        time.sleep(5)

    if "C" in args.phases:
        cases = [
            ("빈 질문", "POST", "/chat", {"question": ""}, None),
            ("501자 질문", "POST", "/chat", {"question": "가" * 501}, None),
            ("JSON 아님", "POST", "/chat", None, b"question=hello"),
            ("JSON 배열", "POST", "/chat", ["졸업학점"], None),
            ("GET /chat (없는 경로)", "GET", "/chat", None, None),
            ("GET /admin (없는 경로)", "GET", "/admin", None, None),
        ]
        rows = []
        for name, method, path, body, raw in cases:
            r = call(api, method, path, body, raw)
            print(f"  {name}: {r['status']} {json.dumps(r['body'], ensure_ascii=False)[:80]}")
            rows.append({"case": name, "method": method, "path": path, "status": r["status"],
                         "clientMs": r["clientMs"], "body": r["body"]})
        keep("C-잘못된요청", rows)
        time.sleep(5)

    if "D" in args.phases:
        with ThreadPoolExecutor(max_workers=40) as pool:
            results = list(pool.map(lambda _: call(api, "GET", "/health", timeout=15), range(40)))
        rows = [{"status": r["status"], "clientMs": r["clientMs"],
                 "body": r["body"] if r["status"] != 200 else {"status": r["body"].get("status")}} for r in results]
        keep("D-순간몰림", rows)

    os.makedirs(os.path.join(ROOT, "results"), exist_ok=True)
    out = os.path.join(ROOT, "results", f"traffic-{RUN_ID}.json")
    json.dump({"runId": RUN_ID, "api": api, "summary": summary, "records": records},
              open(out, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    print(f"== 결과 저장: {out}")

    if args.upload:
        account = subprocess.run(["aws", "sts", "get-caller-identity", "--query", "Account", "--output", "text"],
                                 check=True, capture_output=True, text=True).stdout.strip()
        key = f"s3://cnu-guide-docs-{account}/ops/traffic-{RUN_ID}.json"
        subprocess.run(["aws", "s3", "cp", out, key, "--only-show-errors", "--content-type", "application/json; charset=utf-8"], check=True)
        url = subprocess.run(["aws", "s3", "presign", key, "--expires-in", "3600"], check=True,
                             capture_output=True, text=True).stdout.strip()
        print(f"== 업로드: {key}\n   확인 주소(1시간): {url}")


if __name__ == "__main__":
    main()
