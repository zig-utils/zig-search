#!/usr/bin/env python3
"""Compares two zig-search binaries: how fast each imports, merges and answers, and how long its
searches take while a large import runs.

    python3 tools/compare_speed.py <old binary> <new binary> [documents]

Both run side by side and are asked in turn, so that a busy machine slows both. A line is marked
when the new one is more than 15 % slower. Times are the fastest fifth's, and for the
imports the middle one of five, which noise moves least.
"""
import http.client
import json
import os
import random
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

KEY = "local-compare"
COLLECTION = "/v1/collections/c"


class Server:
    def __init__(self, binary: str, root: str, name: str):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            self.port = probe.getsockname()[1]
        self.name = name
        self.process = subprocess.Popen(
            [binary, "serve", os.path.join(root, name), "--port", str(self.port), "--no-sync", "--cache-mb", "0"],
            env={**os.environ, "ZIG_SEARCH_ADMIN_KEY": KEY},
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True,
        )
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", self.port), timeout=1).close()
                break
            except OSError:
                time.sleep(0.05)
        self.connection = self.connect()

    def connect(self) -> http.client.HTTPConnection:
        return http.client.HTTPConnection("127.0.0.1", self.port, timeout=120)

    def ask(self, method: str, path: str, body: str, connection=None) -> bytes:
        connection = connection or self.connection
        connection.request(method, path, body, {"Authorization": f"Bearer {KEY}"})
        response = connection.getresponse()
        answer = response.read()
        if response.status >= 300:
            raise SystemExit(f"{self.name}: {method} {path}: {response.status} {answer[:300]!r}")
        return answer

    def stop(self) -> None:
        try:
            os.killpg(self.process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        self.process.wait()


def line(what: str, old: float, new: float, unit: str, least: float = 0.02) -> None:
    change = 100 * (new / old - 1) if old else 0
    print(f"{what:<58} old {old:9.2f} {unit}  new {new:9.2f} {unit}  {change:+6.0f} %{'  SLOWER' if change > 15 and new - old > least else ''}", flush=True)


def main() -> None:
    count = int(sys.argv[3]) if len(sys.argv) > 3 else 150_000
    rng = random.Random(1)
    common = "street main park london river north south hill green king queen church mill station road lane".split()
    words = common + ["".join(rng.choice("abcdefghilmnoprstu") for _ in range(rng.randint(4, 8))) for _ in range(4000)]
    documents = [
        json.dumps({
            "id": str(i),
            "t": " ".join(rng.choice(words) if rng.random() < 0.5 else rng.choice(common) for _ in range(4)),
            "n": rng.randint(0, 10**6),
            "g": [rng.uniform(-80, 80), rng.uniform(-179, 179)],
        }) for i in range(count)
    ]
    questions = [
        {"q": "main street"}, {"q": "kingg chrch"}, {"q": "nor"}, {"q": words[40]}, {"q": "park", "sort": "-n"},
        {"q": "", "sort": "g@50:10"}, {"q": "river road", "filter": "n > 500000", "count": True},
        {"q": '"green lane"'}, {"q": "hill -king", "count": True}, {"q": "main street", "bm25": True},
        {"q": "", "filter": "n > 900000", "sort": "n"}, {"q": "church", "facets": "n", "count": True},
    ]
    root = tempfile.mkdtemp(prefix="zig-search-compare-")
    servers: list[Server] = []
    try:
        for name, binary in (("old", sys.argv[1]), ("new", sys.argv[2])):
            servers.append(Server(binary, root, name))
        schema = json.dumps({"fields": ["t"], "columns": [{"name": "n", "type": "int"}, {"name": "g", "type": "geo"}]})
        took = []
        for server in servers:
            server.ask("PUT", COLLECTION, schema)
            began = time.perf_counter()
            for at in range(0, count, 25_000):
                server.ask("POST", COLLECTION + "/documents", "\n".join(documents[at:at + 25_000]))
            imported = time.perf_counter()
            server.ask("POST", COLLECTION + "/optimize", "")
            took.append((imported - began, time.perf_counter() - imported))
        line(f"import {count} documents", took[0][0], took[1][0], "s ")
        line("optimize", took[0][1], took[1][1], "s ")

        for question in questions:
            body = json.dumps(question)
            times: list[list[float]] = [[], []]
            for _ in range(200):
                for server, kept in zip(servers, times):
                    began = time.perf_counter()
                    server.ask("POST", COLLECTION + "/search", body)
                    kept.append(time.perf_counter() - began)
            old, new = (sorted(kept)[len(kept) // 5] * 1e3 for kept in times)
            line(body, old, new, "ms")

        # One import of everything again, and searches beside it.
        again = "\n".join(documents)
        rounds: list[list[tuple[float, ...]]] = [[], []]
        for turn in range(5):
            for server, kept in list(zip(servers, rounds))[:: 1 if turn % 2 == 0 else -1]:
                other = server.connect()
                writer = threading.Thread(target=server.ask, args=("POST", COLLECTION + "/documents", again, other))
                beside: list[float] = []
                began = time.perf_counter()
                writer.start()
                while writer.is_alive():
                    asked = time.perf_counter()
                    server.ask("POST", COLLECTION + "/search", json.dumps({"q": rng.choice(words) + " " + rng.choice(words)[:3]}))
                    beside.append(time.perf_counter() - asked)
                    time.sleep(0.002)
                writer.join()
                beside.sort()
                kept.append((time.perf_counter() - began, beside[len(beside) // 2] * 1e3, beside[int(len(beside) * 0.95)] * 1e3, beside[-1] * 1e3))
        # The middle one of the rounds, for each number by itself.
        results = [[sorted(one[i] for one in kept)[len(kept) // 2] for i in range(4)] for kept in rounds]
        for i, what in enumerate(("replace every document in one request", "a search meanwhile: median", "a search meanwhile: 95th percentile", "a search meanwhile: the longest")):
            line(what, results[0][i], results[1][i], "s " if i == 0 else "ms", 0.05 if i == 0 else 2)
    finally:
        for server in servers:
            server.stop()
        shutil.rmtree(root, ignore_errors=True)


main()
