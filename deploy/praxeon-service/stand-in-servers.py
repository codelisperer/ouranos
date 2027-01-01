#!/usr/bin/env python3
"""The servers the Praxeon service talks to, as one stand-in for the image's check in CI (#1517).

It answers as llama-server (chat, embeddings, /tokenize), Text Embeddings Inference (/rerank) and
Apache Tika (/rmeta/html) do, on one port. It holds no model. Its chat answer is made from the
prompt it is sent, so the answer is right only when the service retrieved the right passage. The
check it belongs to is about the image: that the program in it starts, reaches Postgres, and answers
over HTTP. praxeon/tests/service-tests.lisp tests the service itself.
"""
import json
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

WORDS = ("payout", "refund", "privacy")


def counts(text):
    return [float(text.lower().count(word)) for word in WORDS] + [0.1]


def chat(prompt):
    # Each passage starts with a line such as "[1] (document handbook, Payouts)".
    parts = re.split(r"^\[(\d+)\] \(document .*$", prompt.split("\nQuestion: ")[0], flags=re.M)
    for number, text in zip(parts[1::2], parts[2::2]):
        if "first business day" in text:
            return "It is sent on the first business day [%s]." % number
    return "The passages do not say."


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        if self.path == "/rmeta/html":
            # The document's bytes are the XHTML Tika would have made of it.
            return [{"X-TIKA:content": body.decode()}]
        request = json.loads(body)
        if self.path == "/v1/embeddings":
            texts = request["input"]
            texts = [texts] if isinstance(texts, str) else texts
            return {"data": [{"index": i, "embedding": counts(t)} for i, t in enumerate(texts)]}
        if self.path == "/tokenize":
            pieces = re.findall(r"\s*\S+|\s+$", request["content"])
            return {"tokens": [{"id": 1, "piece": piece} for piece in pieces]}
        if self.path == "/rerank":
            return [{"index": i, "score": counts(t)[0]} for i, t in enumerate(request["texts"])]
        if self.path == "/v1/chat/completions":
            text = chat(request["messages"][-1]["content"])
            return {"choices": [{"finish_reason": "stop",
                                 "message": {"role": "assistant", "content": text}}],
                    "usage": {"prompt_tokens": 1, "completion_tokens": 1}}
        return None

    def do_POST(self):
        answer = self.answer()
        data = json.dumps(answer).encode()
        self.send_response(404 if answer is None else 200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_PUT = do_POST


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 9000), Handler).serve_forever()
