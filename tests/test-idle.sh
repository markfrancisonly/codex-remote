#!/usr/bin/env bash
# Exercise the CLI against scripted native RPC responses, without a live server.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -B - <<'PY'
import contextlib
import io
import json
import runpy
import sys
import unittest
from unittest.mock import patch

main = runpy.run_path("codex-rc-status.py")["main"]
ROOT, CHILD, LEAF = ["00000000-0000-0000-0000-%012d" % i for i in range(3)]


class Server:
    deadline = float("inf")

    def __init__(self):
        self.loaded_reads = 0
        self.reads = []
        self.parents = {ROOT: None, CHILD: ROOT, LEAF: CHILD}
        self.states = {ROOT: "idle", CHILD: "idle", LEAF: "notLoaded"}
        self.change = lambda method, params, result: result
        self.messages = []

    def handshake(self):
        pass

    def close(self):
        pass

    def recv_message(self):
        return json.dumps(self.messages.pop(0)).encode()

    def send(self, request):
        method = request["method"]
        params = request.get("params", {})
        if method == "initialized":
            return
        if method == "initialize":
            result = {}
        elif method == "remoteControl/status/read":
            result = {"status": "connected"}
        elif method == "thread/loaded/list":
            if "cursor" not in params:
                self.loaded_reads += 1
                result = {"data": [ROOT], "nextCursor": "next"}
            else:
                result = {"data": [CHILD]}
        elif method == "thread/list":
            assert params["useStateDbOnly"] and "subAgentThreadSpawn" in params["sourceKinds"]
            ids = [LEAF] if params["archived"] else [CHILD] if params["ancestorThreadId"] == ROOT else []
            result = {"data": [{"id": k, "parentThreadId": self.parents[k]} for k in ids]}
        elif method == "thread/read":
            assert params["includeTurns"] is False
            key = params["threadId"]
            self.reads.append(key)
            result = {"thread": {"id": key, "parentThreadId": self.parents[key],
                                 "status": {"type": self.states[key]}}}
        else:
            raise AssertionError(method)
        result = self.change(method, params, result)
        self.messages.append({"method": "remoteControl/status/changed", "params": {"status": "connected"}})
        self.messages.append({"id": request["id"], **({"result": result} if result is not None
                                                       else {"error": {"message": "refused"}})})


class IdleTest(unittest.TestCase):
    def probe(self, server, *args):
        out = io.StringIO()
        with patch.dict(main.__globals__, Conn=lambda path: server), patch.object(sys, "argv", ["probe", *args]), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = main()
        return code, out.getvalue().strip()

    def blocked(self, server):
        code, output = self.probe(server, "--require-idle")
        self.assertNotEqual(code, 0)
        self.assertNotIn("codex-idle-v1", output)

    def test_status_contract(self):
        self.assertEqual(self.probe(Server(), "--json"), (0, '{"status": "connected"}'))
        self.assertTrue(self.probe(Server())[1].startswith("connected ("))
        self.assertNotEqual(self.probe(Server(), "--require-idel")[0], 0)

    def test_stable_paginated_inventory(self):
        server = Server()
        self.assertEqual(self.probe(server, "--require-idle"), (0, "codex-idle-v1"))
        self.assertEqual(server.loaded_reads, 3)
        self.assertCountEqual(server.reads, [ROOT, CHILD, LEAF] * 2)

    def test_active_unknown_or_unloaded_root(self):
        for key, state in [(LEAF, "active"), (ROOT, "unknown"), (CHILD, "notLoaded")]:
            server = Server()
            server.states[key] = state
            self.blocked(server)

    def test_membership_and_status_changes(self):
        for turn in (2, 3):
            server = Server()
            server.change = lambda m, p, r: ({"data": []} if m == "thread/loaded/list"
                                             and server.loaded_reads == turn else r)
            self.blocked(server)
        server = Server()
        def activate(method, params, result):
            if method == "thread/read" and server.loaded_reads == 2:
                result["thread"]["status"]["type"] = "active"
            return result
        server.change = activate
        self.blocked(server)

    def test_broken_ancestry(self):
        for parent in (None, LEAF, "00000000-0000-0000-0000-000000000099"):
            server = Server()
            server.parents[LEAF] = parent
            self.blocked(server)
        server = Server()
        server.change = lambda m, p, r: {"data": []} if m == "thread/list" else r
        self.blocked(server)

    def test_invalid_pages_and_rpc_failure(self):
        for page in (None, {}, {"data": [], "nextCursor": "x"}, {"data": [ROOT, ROOT]},
                     {"data": ["invalid"]}, {"data": [ROOT], "nextCursor": "again"}):
            server = Server()
            server.change = lambda m, p, r: page if m == "thread/loaded/list" else r
            self.blocked(server)
        for method in ("initialize", "thread/list", "thread/read"):
            server = Server()
            server.change = lambda m, p, r: None if m == method else r
            self.blocked(server)


unittest.main()
PY
