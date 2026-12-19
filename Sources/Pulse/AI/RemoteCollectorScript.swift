// Sent to python3 on stdin. Only the compact snapshot or a conditional acknowledgement leaves the server.
enum RemoteCollectorScript {
    static let source = #"""
import os
import sys
import json
import sqlite3
import hashlib
import gzip
import time
import datetime
from pathlib import Path

HOME = Path.home()
CACHE = HOME / ".cache/pulse/collector_cache_v1.json"
UNKNOWN = [None, "未归属"]
NOW = time.time()
files = {}
databases = {}
projects = {}
records = []
sessions = []
dirty = False


def timestamp(value):
    if not isinstance(value, str):
        return None
    try:
        text = value.replace("Z", "+00:00")
        # Python before 3.11 accepts only three or six fractional digits.
        if "." in text:
            base, tail = text.split(".", 1)
            i = 0
            while i < len(tail) and tail[i].isdigit():
                i += 1
            text = base + "." + tail[:i][:6].ljust(6, "0") + tail[i:]
        return datetime.datetime.fromisoformat(text).timestamp()
    except (ValueError, OverflowError, OSError):
        return None


def label(value, fallback):
    return " ".join((value or "").split())[:80] or fallback


def project(raw):
    if not isinstance(raw, str):
        return UNKNOWN
    if raw in projects:
        return projects[raw]
    path = raw
    if path.startswith("file://"):
        parts = path[7:].split("%")
        data = bytearray(parts[0].encode())
        for part in parts[1:]:
            try:
                data.extend(bytes.fromhex(part[:2]) + part[2:].encode())
            except ValueError:
                data.extend(("%" + part).encode())
        path = data.decode("utf-8", "replace")
    if not os.path.isabs(path):
        return UNKNOWN
    root = Path(os.path.normpath(path))
    current = Path(os.path.realpath(path))
    for parent in (current, *current.parents):
        if (parent / ".git").exists():
            root = parent
            break
    projects[raw] = [str(root), root.name or "/"]
    return projects[raw]


def claude_directory(name):
    def matches(parent, suffix):
        for end in range(1, len(suffix) + 1):
            if end < len(suffix) and suffix[end] != "-":
                continue
            child = parent / suffix[:end]
            if child.is_dir():
                if end == len(suffix):
                    yield str(child)
                else:
                    yield from matches(child, suffix[end + 1:])
    if name.startswith("-"):
        paths = matches(Path("/"), name[1:])
        first = next(paths, None)
        if first and next(paths, None) is None:
            return project(first)
    return UNKNOWN


def count(obj, key):
    value = obj.get(key)
    return max(0, value) if type(value) is int else 0


def state(s, name, detail=""):
    s["state"], s["detail"] = name, detail


def initial(sid, model, modified):
    return dict(id=sid, model=model, at=modified, project=UNKNOWN, state="idle",
                detail="", rows=[], line=0)


def tail(path, make, consume, fast_skip=None):
    """Commit only newline-terminated bytes. Recover from rotation and rewrites."""
    global dirty
    key = str(path)
    old = cache["files"].get(key)
    stat = path.stat()
    if old and (old["inode"], old["mtime_ns"], old["size"]) == (
            stat.st_ino, stat.st_mtime_ns, stat.st_size):
        files[key] = old
        return old["state"]
    with path.open("rb") as stream:
        stat = os.fstat(stream.fileno())
        growing = old and old["inode"] == stat.st_ino and stat.st_size > old["size"]
        if growing:
            marker = bytes.fromhex(old["boundary"])
            stream.seek(old["offset"] - len(marker))
            growing = stream.read(len(marker)) == marker
        offset = old["offset"] if growing else 0
        s = old["state"] if growing else make(stat.st_mtime)
        stream.seek(offset)
        while offset < stat.st_size:
            line = stream.readline(stat.st_size - offset)
            if not line.endswith(b"\n"):
                break
            offset += len(line)
            s["line"] += 1
            if fast_skip is not None and fast_skip(s, line[:384], stat.st_mtime):
                continue
            try:
                event = json.loads(line)
            except (ValueError, UnicodeError):
                continue
            if isinstance(event, dict):
                consume(s, event, stat.st_mtime)
        stream.seek(max(0, offset - 64))
        marker = stream.read(min(offset, 64))
    files[key] = dict(inode=stat.st_ino, mtime_ns=stat.st_mtime_ns, size=stat.st_size,
                      offset=offset, boundary=marker.hex(), state=s)
    dirty = True
    return s


def database(path, query):
    global dirty
    if not path.exists():
        return {}
    stamp = []
    for item in (path, Path(str(path) + "-wal"), Path(str(path) + "-journal")):
        try:
            st = item.stat()
            stamp.extend([st.st_ino, st.st_mtime_ns, st.st_size])
        except FileNotFoundError:
            stamp.append(None)
    key = str(path)
    entry = cache["databases"].get(key)
    if not entry or entry["stamp"] != stamp:
        db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
        try:
            entry = dict(stamp=stamp, rows=query(db))
        finally:
            db.close()
        dirty = True
    databases[key] = entry
    return entry["rows"]


# Internal row: id, model, timestamp, input, cached, output, reasoning, duration, TPS, project.
def emit(s, provider, app, title, updated, status, detail, emit_session=True):
    total = 0
    latest = None
    for row in s["rows"]:
        if row is None:
            continue
        rid, model, ts, inp, cached, out, reasoning, duration, tps, proj = row
        total += inp + out
        if tps is not None:
            latest = tps
        row_prov = "C" if (provider == "M" and "claude" in str(model).lower()) else provider
        records.append([rid, row_prov, app, model, ts, inp, cached, out, reasoning, duration,
                        tps, s["id"], title, *(proj or s["project"])])
    if emit_session and (total or status != "idle" or provider == "G"):
        sess_prov = "C" if (provider == "M" and "claude" in str(s["model"]).lower()) else provider
        sessions.append([s["id"], sess_prov, app, title, s["model"], status, detail,
                         updated, total, latest, *s["project"]])


def thread_metadata(db):
    cols = {r[1] for r in db.execute("pragma table_info(threads)")}
    # Codex can copy the first prompt into the title. Only export a distinct saved title.
    if "id" not in cols:
        return {}
    fields = [key if key in cols else "NULL" for key in ("title", "model", "first_user_message")]
    result = {}
    for sid, title, model, first in db.execute("select id," + ",".join(fields) + " from threads"):
        title = label(title, "")
        prompt = label(first, "")
        result[sid] = [title if prompt and not prompt.startswith(title.rstrip("…")) else "", model]
    return result


def apply_timing(s, turn):
    timing = s["timings"].get(turn)
    if not timing:
        return
    indices = s["indices"].get(turn, [])
    duration, generation = timing
    rate = sum(s["rows"][i][5] for i in indices) / generation
    for i in indices:
        s["rows"][i][7:9] = [duration, rate if generation >= .05 and .1 <= rate <= 2500 else None]


def codex_usage(s, p, ts, usage, turn, explicit):
    inp, cached, out, reasoning = usage
    if not (inp or out):
        return
    # Pair the two representations one-for-one, even across sync boundaries.
    # A distinct legacy-only request in the same turn still contributes its usage.
    unmatched = s["unmatched"].setdefault(turn, {})
    key = "%d:%d" % (inp, out)
    pending = unmatched.setdefault(key, [])
    if pending and pending[-1][0] != explicit:
        _, index = pending.pop()
        if not pending:
            del unmatched[key]
        if not explicit:
            return
    else:
        index = len(s["rows"])
        s["indices"].setdefault(turn, []).append(index)
        s["rows"].append(None)
        pending.append([explicit, index])
    rid = p.get("response_id") or (s["id"][7:] + "-" + str(s["line"]))
    s["rows"][index] = ["codex::" + rid, p.get("model") or s["model"], ts, inp, cached,
                        out, reasoning, None, None, s["project"]]
    apply_timing(s, turn)


def usage_counts(u):
    return [count(u, k) for k in ("input_tokens", "cached_input_tokens", "output_tokens",
                                  "reasoning_output_tokens")]


def codex_turn(s, turn):
    # Older logs first reveal the turn ID in the usage or completion event.
    if turn and s.pop("anonymous", False):
        for key in ("indices", "unmatched", "timings"):
            if s["turn"] in s[key]:
                s[key][turn] = s[key].pop(s["turn"])
    if turn:
        s["turn"] = turn
    return s["turn"]


def codex(s, event, modified):
    p = event.get("payload")
    if not isinstance(p, dict):
        return
    kind = event.get("type")
    ts = timestamp(event.get("timestamp")) or modified
    s["at"] = ts
    if kind == "session_meta" and not s.get("meta"):
        s["meta"] = True
        if p.get("id"):
            s["id"] = "codex::" + p["id"]
        s["project"] = project(p.get("cwd"))
        s["model"] = threads.get(s["id"][7:], ["", None])[1] or s["model"]
    elif kind == "turn_context":
        s["model"] = p.get("model") or s["model"]
        s["policy"] = p.get("approval_policy", s.get("policy"))
        codex_turn(s, p.get("turn_id"))
        if p.get("cwd"):
            s["project"] = project(p["cwd"])
    elif kind == "token_usage_record" and isinstance(p.get("usage"), dict):
        turn = codex_turn(s, p.get("turn_id"))
        codex_usage(s, p, ts, usage_counts(p["usage"]), turn, True)
    elif kind == "event_msg":
        sub = p.get("type") or ""
        if sub == "task_started":
            s["turn"] = p.get("turn_id") or ("turn-" + str(s["line"]))
            s["anonymous"] = not p.get("turn_id")
            s["started"] = ts
            state(s, "running", "运行中" if s.get("policy") == "never" else "执行中")
            return
        turn = codex_turn(s, p.get("turn_id"))
        if sub == "turn_aborted":
            state(s, "idle")
        elif sub == "task_complete":
            state(s, "completed")
            s["completed"] = ts
            ms = p.get("duration_ms")
            if not ms and s.get("started") is not None:
                ms = (ts - s["started"]) * 1000
            s["started"] = None
            if isinstance(ms, (int, float)) and ms > 0:
                ttft = p.get("time_to_first_token_ms") or 0
                s["timings"][turn] = [ms / 1000, (ms - ttft if ms > ttft + 80 else ms) / 1000]
                apply_timing(s, turn)
        elif sub == "token_count":
            info = p.get("info") or {}
            last = info.get("last_token_usage")
            cumulative = info.get("total_token_usage")
            usage = usage_counts(last) if isinstance(last, dict) else None
            if isinstance(cumulative, dict):
                totals = usage_counts(cumulative)
                previous = s.get("cumulative")
                if previous == totals:
                    return
                if usage is None:
                    usage = [max(0, a-b) for a, b in zip(totals, previous or [0]*4)]
                s["cumulative"] = totals
            if usage:
                codex_usage(s, p, ts, usage, turn, False)
        elif any(key in sub for key in ("approval", "request_user_input", "elicitation")):
            state(s, "needsAction", "等待你确认权限或输入")


def claude(s, event, modified):
    kind = event.get("type")
    if event.get("cwd"):
        s["project"] = project(event["cwd"])
    main = not event.get("isSidechain")
    ts = timestamp(event.get("timestamp"))
    if main and kind in ("custom-title", "ai-title"):
        s["title"] = label(event.get("customTitle") or event.get("aiTitle"), "")
    if main and kind == "system" and event.get("subtype") == "turn_duration":
        state(s, "completed")
        s["at"] = ts or modified
        s["questions"].clear()
    msg = event.get("message")
    if kind not in ("user", "assistant") or not isinstance(msg, dict):
        return
    blocks = msg.get("content")
    blocks = [b for b in blocks if isinstance(b, dict)] if isinstance(blocks, list) else []
    results = [b for b in blocks if b.get("type") == "tool_result"]
    if kind == "user" and not results and event.get("isMeta"):
        return
    previous = s.get("previous")
    dt = ts - previous if ts and previous else 0
    s["previous"] = ts
    if main:
        s["at"] = ts or modified
        state(s, "running", "运行中")
        if kind == "user":
            if not results:
                s["questions"].clear()
            for b in results:
                s["questions"].pop(b.get("tool_use_id"), None)
        else:
            for b in blocks:
                if b.get("name") == "AskUserQuestion":
                    s["questions"][b.get("id") or str(s["line"])] = True
            if msg.get("stop_reason") in ("end_turn", "stop_sequence"):
                state(s, "completed")
                s["questions"].clear()
    u = msg.get("usage")
    if kind != "assistant" or not isinstance(u, dict) or not msg.get("model"):
        return
    cached = count(u, "cache_read_input_tokens")
    inp = count(u, "input_tokens") + count(u, "cache_creation_input_tokens") + cached
    out = count(u, "output_tokens")
    if not (inp or out):
        return
    s["model"] = msg["model"]
    key = msg.get("id") or event.get("uuid") or ("line-" + str(s["line"]))
    idx = s["indices"].get(key)
    old = s["rows"][idx] if idx is not None else None
    out = max(out, old[5] if old else 0)
    dt = ((old[7] if old else None) or (dt if .2 <= dt <= 180 else None)) if out else None
    row = [s["id"] + "::" + key, s["model"], old[2] if old else ts or modified,
           inp, cached, out, 0, dt, out / dt if dt else None, s["project"]]
    if old:
        s["rows"][idx] = row
    else:
        s["indices"][key] = len(s["rows"])
        s["rows"].append(row)


def extract_head_ts(head, key_bytes):
    pos = head.find(key_bytes)
    if pos < 0:
        return None
    i = pos + len(key_bytes)
    n = len(head)
    while i < n and head[i] in (32, 9):
        i += 1
    if i >= n or head[i] != 34:
        return None
    i += 1
    end = head.find(b'"', i)
    if end <= i:
        return None
    try:
        return timestamp(head[i:end].decode("ascii"))
    except UnicodeError:
        return None


def codex_fast_skip(s, head, modified):
    if (b'"response_item"' in head or b'"compacted"' in head or b'"world_state"' in head or
            b'"item_completed"' in head or b'"thread_settings_applied"' in head):
        s["at"] = extract_head_ts(head, b'"timestamp":') or modified
        return True
    return False


def summaries(db):
    cols = {r[1] for r in db.execute("pragma table_info(conversation_summaries)")}
    if "conversation_id" not in cols:
        return {"rows": {}, "parents": {}}
    parents = {}
    if db.execute("select 1 from sqlite_master where type='table' and name='conversation_parents'").fetchone():
        pcols = {r[1] for r in db.execute("pragma table_info(conversation_parents)")}
        ccol = "conversation_id" if "conversation_id" in pcols else ("child_conversation_id" if "child_conversation_id" in pcols else "")
        pcol = "parent_id" if "parent_id" in pcols else ("parent_conversation_id" if "parent_conversation_id" in pcols else "")
        if ccol and pcol:
            for child, parent in db.execute("select %s,%s from conversation_parents" % (ccol, pcol)):
                if child and parent:
                    parents[child] = parent
    extras = [k if k in cols else "''" for k in ("workspace_uris", "project_id", "parent_conversation_id")]
    busy = "not_fully_idle" if "not_fully_idle" in cols else "0"
    sql = "select conversation_id,title,status,last_modified_time," + ",".join([busy] + extras)
    rows, folders = {}, {}
    for cid, title, status, modified, busy, raw, pid, inline_parent in db.execute(sql + " from conversation_summaries"):
        if cid and inline_parent and cid not in parents:
            parents[cid] = inline_parent
        ts = timestamp(modified)
        if not cid or not ts or ts <= 1000000000:
            continue
        try:
            uris = json.loads(raw)
        except (ValueError, TypeError):
            uris = [raw]
        ws = UNKNOWN
        for uri in uris if isinstance(uris, list) else [uris]:
            ws = project(uri)
            if ws[0]:
                break
        if pid and ws[0]:
            folders.setdefault(pid, ws[1])
        rows[cid] = [label(title, "Antigravity 对话"), status or "", ts, bool(busy), ws, pid]
    for row in rows.values():
        pid = row.pop()
        if not pid or pid == "outside-of-project":
            if not row[4][0]:
                row[4] = ["antigravity-project://outside-of-project", "独立对话"]
        elif pid != "default-cli-project":
            row[4] = [row[4][0] or ("antigravity-project://" + pid), folders.get(pid, "Antigravity 项目 · " + pid[:6])]
    return {"rows": rows, "parents": parents}


def feedback(call):
    args = call.get("args") or call.get("arguments") or {}
    name = call.get("name")
    if not isinstance(args, dict):
        args = {}
    return (name == "ask_question" or (name == "notify_user" and args.get("BlockedOnUser")) or
            (name in ("write_file", "edit_file") and (args.get("ArtifactMetadata") or {}).get("RequestFeedback")))


def antigravity(s, event, modified):
    ts = timestamp(event.get("created_at"))
    if s.pop("pending", False) and ts:
        last = s["rows"][-1]
        dt = ts - last[2]
        if .2 <= dt <= 180 and last[5]:
            rate = last[5] / dt
            last[7:9] = [dt, rate if .5 <= rate <= 1500 else None]
    s["at"] = ts or modified
    planner = event.get("type") == "PLANNER_RESPONSE"
    status = event.get("status")
    ask = planner and any(feedback(c) for c in event.get("tool_calls") or [] if isinstance(c, dict))
    s["detail"] = ("等待你回答问题或确认" if ask or (status == "RUNNING" and s.get("feedback")) else
                   "等待你确认或操作" if status in ("WAITING", "WAITING_FOR_USER") else "")
    s["feedback"] = ask
    step = event.get("step_index", s.get("steps", 0))
    s["steps"] = s.get("steps", 0) + 1
    cached = count(event, "cache_read_tokens")
    inp = cached + count(event, "input_tokens")
    out = count(event, "output_tokens")
    if planner and (inp or out):
        s["model"] = event.get("model") or s["model"]
        s["pending"] = ts is not None
        s["rows"].append([s["id"] + "::" + str(step), s["model"], s["at"], inp, cached,
                          out, 0, None, None, None])


codex_files = sorted((HOME / ".codex/sessions").glob("*/*/*/*.jsonl"))
claude_files = sorted((HOME / ".claude/projects").glob("*/*.jsonl"))
codex_db = HOME / ".codex/state_5.sqlite"
agy_sources = []
for folder, app in (("antigravity", "Antigravity"), ("antigravity-ide", "Antigravity IDE"),
                    ("antigravity-cli", "Antigravity CLI")):
    root = HOME / ".gemini" / folder
    paths = {p.parents[2].name: p for p in (root / "brain").glob("*/.system_generated/logs/transcript.jsonl")}
    agy_sources.append((app, root / "conversation_summaries.db", paths))
t3_agy_root = HOME / ".t3/userdata/providers/antigravity"
if t3_agy_root.is_dir():
    for acp in sorted(t3_agy_root.glob("*/antigravity-acp")):
        if acp.is_dir():
            paths = {p.parents[2].name: p for p in (acp / "brain").glob("*/.system_generated/logs/transcript.jsonl")}
            agy_sources.append(("T3 Code", acp / "conversation_summaries.db", paths))


def compact(obj):
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()


def fingerprint():
    paths = codex_files + claude_files
    for _, _, transcripts in agy_sources:
        paths.extend(sorted(transcripts.values()))
    for db in [codex_db] + [db for _, db, _ in agy_sources]:
        paths.extend((db, Path(str(db) + "-wal"), Path(str(db) + "-journal")))
    digest = hashlib.sha256(compact([os.environ.get("PULSE_REV"), os.environ.get("PULSE_TZ")]))
    for path in paths:
        try:
            st = path.stat()
            stamp = [str(path), st.st_ino, st.st_mtime_ns, st.st_size]
        except FileNotFoundError:
            stamp = [str(path), None]
        digest.update(compact(stamp))
    return digest.hexdigest()


# A source change, state transition, or rolling cutoff crossing invalidates the fast path.
deadline = float("inf")


def expires_at(ts):
    global deadline
    if ts >= NOW:
        deadline = min(deadline, ts)


def unchanged():
    sys.stdout.buffer.write(gzip.compress(b'{"v":2,"u":1}'))
    sys.exit(0)


def antigravity_fast_skip(s, head, modified):
    if b'"PLANNER_RESPONSE"' in head[:280]:
        return False
    ts = extract_head_ts(head, b'"created_at":')
    if s.pop("pending", False) and ts:
        last = s["rows"][-1]
        dt = ts - last[2]
        if .2 <= dt <= 180 and last[5]:
            rate = last[5] / dt
            last[7:9] = [dt, rate if .5 <= rate <= 1500 else None]
    s["at"] = ts or modified
    s["steps"] = s.get("steps", 0) + 1
    return True


def collect():
    for path in codex_files:
        def make(ts):
            return dict(initial("codex::" + path.name, "gpt", ts), indices={}, timings={}, unmatched={}, turn="initial", anonymous=True)
        s = tail(path, make, codex, codex_fast_skip)
        title = threads.get(s["id"][7:], [""])[0] or (s["project"][1] if s["project"][0] else "Codex 会话")
        status, detail = s["state"], s["detail"]
        age = NOW - s["at"]
        if status in ("running", "needsAction"):
            expires_at(s["at"] + (600 if status == "running" else 1800))
        if (status == "running" and age >= 600) or (status == "needsAction" and age >= 1800):
            status, detail = "stalled", 0
        emit(s, "G", "Codex", label(title, "Codex 会话"), s.get("completed", s["at"]) if status == "completed" else s["at"], status, detail)

    for path in claude_files:
        def make(ts):
            sid = "Claude Code::" + path.parent.name + "::" + path.stem
            s = initial(sid, "claude", ts)
            s.update(indices={}, questions={}, project=claude_directory(path.parent.name))
            return s
        s = tail(path, make, claude)
        status, detail = ("needsAction", "等待你回答问题") if s["questions"] else (s["state"], s["detail"])
        age = NOW - s["at"]
        if status in ("running", "needsAction"):
            expires_at(s["at"] + 120)
        if status in ("running", "needsAction") and age >= 120:
            status, detail = "stalled", 0
        title = s.get("title") or (s["project"][1] if s["project"][0] else "Claude Code 对话")
        emit(s, "C", "Claude Code", label(title, "Claude Code 对话"), s["at"], status, detail)

    for app, db, paths in agy_sources:
        db_snap = database(db, summaries)
        if isinstance(db_snap, dict) and "rows" in db_snap:
            rows, parents = db_snap["rows"], db_snap.get("parents", {})
        else:
            rows, parents = db_snap, {}

        def root_row(cid):
            if cid in rows:
                return rows[cid]
            cur, depth = cid, 0
            while cur in parents and depth < 8:
                parent = parents[cur]
                if parent in rows:
                    return rows[parent]
                cur = parent
                depth += 1
            return None

        for cid in rows.keys() | paths.keys():
            is_subagent = cid in parents
            direct = rows.get(cid)
            inherited = root_row(cid) if is_subagent else direct
            title, status, updated, busy, proj = direct or ["Antigravity 对话", "", 0, False, UNKNOWN]
            if inherited and inherited[4][0]:
                proj = inherited[4]
            elif not proj[0]:
                proj = ["antigravity-project://outside-of-project", "独立对话"]
            def make(ts):
                return initial(app + "::" + cid, "gemini", ts)
            s = tail(paths[cid], make, antigravity, antigravity_fast_skip) if cid in paths else make(0)
            updated = max(updated, s["at"])
            age = NOW - updated
            detail = ""
            unlisted_active = (direct is None and cid in paths and age < 45)
            if status == "CASCADE_RUN_STATUS_RUNNING" or busy:
                expires_at(updated + 1800)
            elif unlisted_active:
                expires_at(updated + 45)
            if status == "CASCADE_RUN_STATUS_IDLE" and not busy:
                activity = "completed"
            elif (status == "CASCADE_RUN_STATUS_RUNNING" or busy) and age >= 1800:
                activity, detail = "stalled", 0
            elif ("WAITING" in status or "PENDING" in status or s["detail"]) and age < 1800:
                activity, detail = "needsAction", s["detail"] or "等待你确认或操作"
            elif (status == "CASCADE_RUN_STATUS_RUNNING" and age < 1800) or unlisted_active:
                activity, detail = "running", "运行中"
            else:
                activity = "completed" if direct is not None else "idle"
            emit(dict(s, project=proj), "M", app, title, updated, activity, detail, emit_session=(not is_subagent))


def aggregate(rows):
    # Sorting also fixes the tie-break for the detail limit and the order used for hashing.
    rows.sort(key=lambda r: (-r[4], r[11], r[0]))
    result = [r + [1, 1] for r in rows[:50]]
    buckets = {}
    measured_models = {(r[1], r[3]) for r in result if r[10] is not None}
    latest = {}
    tps_counts = {}
    billable_cache = {}
    for i in range(50, len(rows)):
        row = rows[i]
        ts = row[4]
        if ts >= NOW - 86400:
            expires_at(ts + 86400)
            local = time.localtime(ts)
            # Include UTC offset to distinguish the two hours at a DST fallback.
            period = ("h", local.tm_year, local.tm_yday, local.tm_hour, local.tm_gmtoff)
        else:
            period = ("d", datetime.date.fromtimestamp(ts).toordinal())
        key = (period, row[1], row[2], row[3], row[11], row[13])
        if key not in buckets:
            bucket = row[:] + [0, 0]
            bucket[0] = "bucket-" + hashlib.sha256(compact(key)).hexdigest()[:24]
            bucket[5:11] = [0, 0, 0, 0, None, None]
            buckets[key] = bucket
        bucket = buckets[key]
        for col in (5, 6, 7, 8):
            bucket[col] += row[col]
        if row[9] is not None:
            bucket[9] = (bucket[9] or 0) + row[9]
        if row[10] is not None:
            bucket[10] = (bucket[10] or 0) + row[10]
            tps_counts[key] = tps_counts.get(key, 0) + 1
            model = (row[1], row[3])
            if model not in measured_models:
                latest[bucket[0]] = [ts, row[10]]
                measured_models.add(model)
        if not bucket[12]:
            bucket[12] = row[12]
        billable_cache[key] = billable_cache.get(key, 0) + min(row[5], row[6])
        bucket[15] += 1

    # Sparse exceptions preserve the 17-field row format. Price clamps apply per request.
    samples, billed = {}, {}
    for key, bucket in buckets.items():
        n = tps_counts.get(key, 0)
        if n:
            bucket[10] /= n
            if n != bucket[15]:
                samples[bucket[0]] = n
        if billable_cache[key] != min(bucket[5], bucket[6]):
            billed[bucket[0]] = billable_cache[key]
        result.append(bucket)
    return result, samples, billed, latest


def save_json(path, obj):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_suffix(".%d.tmp" % os.getpid())
    try:
        with tmp.open("w", encoding="utf-8") as stream:
            json.dump(obj, stream, separators=(",", ":"))
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            tmp.unlink()


tag = sys.argv[1] if len(sys.argv) > 1 else None
stamp = fingerprint()
index = CACHE.with_name("snapshot_index_v2.json")
if tag:
    try:
        with index.open(encoding="utf-8") as stream:
            previous = json.load(stream)
        if (tag == previous["etag"] and stamp == previous["stamp"] and
                previous["at"] <= NOW < previous["until"]):
            unchanged()
    except (FileNotFoundError, ValueError, KeyError, TypeError):
        pass

try:
    with CACHE.open(encoding="utf-8") as stream:
        cache = json.load(stream)
except (FileNotFoundError, ValueError):
    cache = {"files": {}, "databases": {}}
threads = database(codex_db, thread_metadata)
collect()
if dirty or not CACHE.exists() or files.keys() != cache["files"].keys() or databases.keys() != cache["databases"].keys():
    save_json(CACHE, {"files": files, "databases": databases})

# Parser state and its per-turn indices are no longer needed for bucketing.
del cache, files, databases, threads
sessions.sort(key=lambda s: (-s[7], s[0]))
if os.environ.get("PULSE_TZ"):
    os.environ["TZ"] = os.environ["PULSE_TZ"]
    time.tzset()
rows, samples, billed, latest = aggregate(records)
del records
payload = dict(v=2, r=rows, s=sessions[:25])
if latest:
    payload["latestTPS"] = latest
if samples:
    payload["tpsCounts"] = samples
if billed:
    payload["billableCache"] = billed
etag = hashlib.sha256(compact(payload)).hexdigest()[:24]
save_json(index, dict(etag=etag, stamp=stamp, at=NOW, until=min(deadline, 253402300799)))
if tag == etag:
    unchanged()
payload.update(e=etag, ts=NOW)
sys.stdout.buffer.write(gzip.compress(compact(payload), compresslevel=1))
"""#
}
