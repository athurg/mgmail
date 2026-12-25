"""Run after swift build. Only synthetic local mail is used."""
from datetime import datetime, timedelta
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

binary = Path(__file__).resolve().parents[1] / ".build/debug/MgmailApp"
email = "a@test.com"


def save(path, obj):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj))


def call(*args, fail=False):
    p = subprocess.run([binary, "cli", *args], env=env, capture_output=True, timeout=10)
    assert p.returncode == int(fail), p.stderr
    return json.loads(p.stderr if fail else p.stdout)


with tempfile.TemporaryDirectory() as tmp:
    env = dict(os.environ, MGMAIL_MCP_ALLOW="", MGMAIL_DATA_DIR=tmp, MGMAIL_ACCOUNT=email)
    root = Path(tmp)
    save(root / "settings.json", {"accounts": [
        {"email": e, "displayName": "Demo"} for e in [email, "b@test.com"]]})
    def cache_for(address):
        h = 0xcbf29ce484222325
        for b in address.encode():
            h = ((h ^ b) * 0x100000001b3) % 2**64
        return root / "Cache" / f"{address[0]}_test_com-{h:016x}"

    base = cache_for(email)
    save(base / "labels/labels.json", [{"id": "INBOX", "name": "Inbox"},
                                      {"id": "Label_1", "name": "Work", "type": "user"}])
    mail = dict(id="a1", threadId="ff", subject="报价", labelIds=["INBOX", "UNREAD"])
    save(base / "pool/pool.json", {"messages": {
        "a1": mail, "a2": dict(mail, id="a2", labelIds=["SPAM"])}})
    msg = dict(id="a1", fromName="Demo", fromEmail=email, to=email, subject="报价",
               bodyHTML="<p>你好 &amp; world</p><script>secret</script>", attachments=[
                   dict(messageID="a1", attachmentId="token", filename="../../note.txt", size=3, mimeType="text/plain")])
    save(base / "thread/ff.json", dict(version=2, subject="报价", messages=[msg]))
    opts = ["--account", email]
    assert len(call("accounts")["accounts"]) == 1
    assert call("labels", *opts)["labels"][0]["id"] == "INBOX"
    assert call("search", "--account", "b@test.com", fail=True)["error"] == "unknown_account"
    assert call("search", *opts, "--limit", "101", fail=True)["error"] == "invalid_arguments"
    assert call("search", *opts, "--query", "subject:报价 is:unread")["total"] == 1
    assert call("search", *opts, "--query", "absent")["total"] == 0
    assert call("search", *opts, "--label", "SPAM")["messages"][0]["id"] == "a2"
    assert call("read", *opts, "--id", "a2", fail=True)["error"] == "body_unavailable"
    assert call("read", *opts, "--id", "a1")["body"] == "你好 & world"

    assert call("refresh", *opts, fail=True)["error"] == "disabled"
    save(root / "ai-permissions.json", [])
    assert call("accounts", fail=True)["error"] == "disabled"
    assert not call("tools")["tools"]
    save(root / "ai-permissions.json", ["read", "write", "download", "refresh"])
    single = [*opts, "--id", "a1"]
    for operation in ["archive", "unarchive", "mark_read", "mark_unread", "refresh"]:
        assert call(operation, *single, fail=True)["error"] == "offline"
    for operation in ["add_label", "remove_label"]:
        assert call(operation, *single, "--label", "INBOX", fail=True)["error"] == "invalid_label"
        assert call(operation, *single, "--label", "Label_1", fail=True)["error"] == "offline"
    assert call("refresh", *opts, fail=True)["error"] == "offline"
    assert call("search", *opts)["messages"][0]["labels"] == mail["labelIds"]
    assert call("read", *single)["attachmentDetails"][0]["index"] == 1
    assert call("download", *single, "--attachment", "2", fail=True)["error"] == "invalid_attachment"
    assert call("download", *single, "--attachment", "1", fail=True)["error"] == "offline"
    cache = base / "attachment" / hashlib.sha256(b"a1:1:3:../../note.txt").hexdigest()
    cache.parent.mkdir()
    cache.write_bytes(b"abc")
    downloaded = call("download", *single, "--attachment", "1")
    path = Path(downloaded["path"])
    assert downloaded["cached"] and path.read_bytes() == b"abc"
    assert path.name == "note.txt" and path.parent.parent == root / "Downloads/Mgmail"

    assert call("groups") == {"groups": []}
    other = "b@test.com"
    settings = json.loads((root / "settings.json").read_text())
    settings["profiles"] = [
        dict(id="p1", name="工作", colorIndex=0, memberEmails=[other, email]),
        dict(id="p2", name="空", colorIndex=1, memberEmails=[]),
        dict(id="p3", name="空", colorIndex=2, memberEmails=[])]
    save(root / "settings.json", settings)
    group = ["--group", "工作"]
    assert call("groups")["groups"] == [dict(id="p1", name="工作", accounts=[email])]
    assert call("unread", *group)["accounts"] == [{"email": email, "unread": 1}]
    assert call("unread", *opts, *group, fail=True)["error"] == "invalid_arguments"
    assert call("search", fail=True)["error"] == "invalid_arguments"
    assert call("unread", "--group", "不存在", fail=True)["error"] == "unknown_group"
    del env["MGMAIL_ACCOUNT"]
    assert call("unread", "--group", "空", fail=True)["error"] == "ambiguous_group"
    assert call("unread", "--group", "p2")["unread"] == 0
    partial = call("unread", *group)
    assert not partial["complete"] and partial["unavailableAccounts"] == [other]
    assert not call("search", *group)["complete"]
    save(cache_for(other) / "pool/pool.json", {"messages": {
        "a1": dict(mail, date=100),
        "a3": dict(mail, id="a3", date=90),
        "a4": dict(mail, id="a4", labelIds=["INBOX", "TRASH", "UNREAD"]),
        "a5": dict(mail, id="a5", labelIds=["UNREAD"]),
        "a6": dict(mail, id="a6", labelIds=["INBOX", "SPAM", "UNREAD"])}})
    assert len(call("accounts", *group)["accounts"]) == 2
    assert call("unread", "--group", "p1")["unread"] == 3
    assert call("unread", "--account", other)["unread"] == 2
    assert call("unread")["unread"] == 3 and call("unread")["complete"]
    for offset, owner in enumerate([other, other, email]):
        page = call("search", *group, "--query", "is:unread", "--label", "INBOX",
                    "--offset", str(offset), "--limit", "1")
        assert page["total"] == 3 and page["messages"][0]["account"] == owner
    assert [a["email"] for a in call("accounts", *group)["accounts"]] == [other, email]
    assert call("groups")["groups"][0]["accounts"] == [other, email]
    assert [a["email"] for a in call("unread", *group)["accounts"]] == [other, email]
    bounds = ["--after", "2001-01-01T08:01:30+08:00", "--before", "2001-01-01T00:01:40Z"]
    assert call("unread", *group, *bounds)["unread"] == 1
    assert call("search", *group, *bounds)["messages"][0]["id"] == "a3"
    assert call("search", *group, "--after", "2000-12-31", "--before", "2001-01-02")["total"] == 2
    for bad in [["--days", "0"], ["--hours", "-1"], ["--days", "1", "--hours", "2"],
                ["--days", "1", "--before", "2026-12-01"], ["--after", "2026-02-29"],
                ["--after", "2026-12-22", "--before", "2026-12-22"], ["--before", "no"]]:
        assert call("search", *group, *bad, fail=True)["error"] == "invalid_arguments"
    # Briefings use local day boundaries and include read mail unless requested otherwise.
    today = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0)
    yesterday = today - timedelta(days=1)
    def stamp(date):
        return date.timestamp() - 978307200
    save(cache_for(other) / "pool/pool.json", {"messages": {
        "before": dict(mail, id="before", date=stamp(yesterday) - 1),
        "start": dict(mail, id="start", date=stamp(yesterday)),
        "end": dict(mail, id="end", date=stamp(today) - 1, labelIds=["INBOX"]),
        "today": dict(mail, id="today", date=stamp(today)),
        "future": dict(mail, id="future", date=stamp(today + timedelta(days=1)))}})
    previous = call("search", *group, "--label", "INBOX", "--period", "yesterday")
    assert [m["id"] for m in previous["messages"]] == ["end", "start"]
    assert call("unread", *group, "--period", "yesterday")["unread"] == 1
    current = call("search", *group, "--period", "today")
    assert [m["id"] for m in current["messages"]] == ["today"]
    assert current["timeRange"]["after"] == previous["timeRange"]["before"]
    for bad in [["--period", "tomorrow"], ["--period", "today", "--days", "1"],
                ["--period", "three-days", "--after", "2026-12-01"]]:
        assert call("search", *group, *bad, fail=True)["error"] == "invalid_arguments"
    now = time.time() - 978307200  # Foundation reference date
    save(cache_for(other) / "pool/pool.json", {"messages": {
        str(i): dict(mail, id=str(i), date=now - hours * 3600)
        for i, hours in enumerate([1, 23, 71, 73, -1])}})
    rolling = call("unread", *group, "--period", "three-days")
    assert rolling["unread"] == call("unread", *group, "--days", "3")["unread"]
    assert rolling["unread"] == 3 and rolling["accounts"][1]["unread"] == 0
    assert call("search", *group, "--hours", "24")["total"] == 2
    window = rolling["timeRange"]
    paged = call("search", *group, "--after", window["after"], "--before", window["before"],
                 "--offset", "2", "--limit", "1")
    assert paged["total"] == 3 and paged["messages"][0]["id"] == "2"
    assert paged["timeRange"] == window
    batch = call("read", *opts, "--ids", "a2,missing,a1")
    assert not batch["complete"] and batch["messages"][0]["error"] == "body_unavailable"
    assert batch["messages"][1]["error"] == "not_found"
    assert batch["messages"][2] == call("read", *single)
    assert call("read", *opts, "--ids", "a1")["complete"]
    for bad in [[], ["--ids", "a1,"], ["--ids", "a1,a1"], ["--ids", "a1", "--id", "a2"],
                ["--ids", "a1", "--offset", "1"], ["--ids", ",".join(map(str, range(21)))]]:
        assert call("read", *opts, *bad, fail=True)["error"] == "invalid_arguments"
    # Exercise the Skill's ordered digest workflow with a fixed range and two pages.
    save(cache_for(other) / "thread/ff.json", dict(version=2, subject="报价", messages=[
        dict(msg, id="0", bodyHTML="<p>第一封</p>"),
        dict(msg, id="2", bodyHTML="<p>" + "信" * 12001 + "</p>")]))
    digest = []
    for account in call("accounts", *group)["accounts"]:
        owner = account["email"]
        rows = []
        while True:
            page = call("search", "--account", owner, "--query", "is:unread", "--label", "INBOX",
                        "--after", window["after"], "--before", window["before"],
                        "--offset", str(len(rows)), "--limit", "2")
            if not page["messages"]:
                break
            ids = ",".join(row["id"] for row in page["messages"])
            rows.extend(call("read", "--account", owner, "--ids", ids)["messages"])
            if len(rows) >= page["total"]:
                break
        digest.append((owner, rows))
    assert [(owner, len(rows)) for owner, rows in digest] == [(other, 3), (email, 0)]
    rows = digest[0][1]
    assert rows[0]["body"] == "第一封" and rows[1]["error"] == "body_unavailable"
    continued = call("read", "--account", other, "--id", "2", "--offset", str(rows[2]["nextOffset"]))
    assert continued["body"] == "信"
    assert call("unread", *group, "--days", "3")["unread"] == 3
    settings["accounts"].append({"email": "c@test.com", "displayName": "Ungrouped"})
    save(root / "settings.json", settings)
    assert call("unread")["unavailableAccounts"] == ["c@test.com"]
    assert call("unread", *group)["complete"]
    assert call("search", *group)["complete"]
    env["MGMAIL_ACCOUNT"] = email
    requests = [
        dict(id=1, method="initialize", params=dict(protocolVersion="2025-11-25",
             capabilities={}, clientInfo=dict(name="test", version="1"))),
        dict(method="notifications/initialized"),
        dict(id=2, method="tools/list"),
        dict(id=3, method="tools/call", params=dict(name="mgmail_search", arguments=dict(account=email))),
        dict(id=4, method="tools/call", params=dict(name="mgmail_search", arguments=dict(account=email, limit=True))),
        dict(id=5, method="ping"),
        dict(id=6, method="tools/call", params=dict(name="mgmail_archive", arguments=dict(account=email, id="a1"))),
        dict(id=7, method="tools/call", params=dict(name="mgmail_unread", arguments=dict(group="工作"))),
        dict(id=8, method="tools/call", params=dict(name="mgmail_read", arguments=dict(account=email, ids=["a2", "missing", "a1"]))),
        dict(id=9, method="tools/call", params=dict(name="mgmail_search", arguments=dict(account=email, period="today")))]
    lines = "".join(json.dumps(dict(jsonrpc="2.0", **r)) + "\n" for r in requests)
    out = subprocess.check_output([binary, "cli", "mcp"], env=env, text=True, input=lines, timeout=10)
    init, listing, search, invalid, ping, denied, unread, bulk, filtered = [json.loads(line)["result"] for line in out.splitlines()]
    assert json.loads(bulk["content"][0]["text"]) == batch
    assert json.loads(filtered["content"][0]["text"])["total"] == 0
    assert json.loads(unread["content"][0]["text"]) == call("unread", *group)
    assert "tools" in init["capabilities"] and len(listing["tools"]) == 6
    assert json.loads(denied["content"][0]["text"])["error"] == "disabled"
    env["MGMAIL_MCP_ALLOW"] = "write,refresh,download"
    enabled = subprocess.check_output([binary, "cli", "mcp"], env=env, text=True, input=lines, timeout=10)
    responses = [json.loads(line)["result"] for line in enabled.splitlines()]
    assert responses[1] == call("tools") and len(responses[1]["tools"]) == 14
    assert json.loads(responses[5]["content"][0]["text"])["error"] == "offline"
    assert json.loads(search["content"][0]["text"]) == call("search", *opts)
    assert invalid["isError"] and ping == {}
    print("CLI + MCP checks passed")
