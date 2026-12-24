#!/usr/bin/env bats
# Local viewer web/index.html: static safety/CSP checks, pure decision logic (freshness, stale/clock-skew,
# live-region transitions, threads, duplicate-file/orphan handling, open requests, seq reset, passthrough),
# loadScript timeout race & pollOnce behavior, focus/tab return, DOM escaping under hostile payloads,
# made-up fixture verification, real CLI export integration, and 1,500-message scale check (incl. openThread).

load helpers

WEB_HTML="$ROOTDIR/web/index.html"
FIX_DIR="$ROOTDIR/test/fixtures/web"

need_node() {
  if ! command -v node >/dev/null 2>&1; then
    if [ -z "${CI:-}" ]; then
      skip "node is required to test web/index.html"
    else
      echo "FAIL: node is required in CI to test web/index.html" >&2
      return 1
    fi
  fi
}

run_web_js() {
  need_node
  node - "$WEB_HTML" "$FIX_DIR" "$1" <<'NODE'
const fs = require("fs");
const vm = require("vm");
const webPath = process.argv[2];
const fixDir = process.argv[3];
const userCode = process.argv[4];
if (!fs.existsSync(webPath)) throw new Error("missing " + webPath);
const html = fs.readFileSync(webPath, "utf8");
const m = html.match(/<script(?:\s[^>]*)?>([\s\S]*?)<\/script>/i);
if (!m) throw new Error("no inline <script> found in web/index.html");
const scriptSrc = m[1];

const ops = { createdTags: [], attrsSet: [], textWrites: [], removed: 0, forbidden: [], scripts: [], timers: [] };
function makeEl(tag) {
  const el = {
    tagName: String(tag).toUpperCase(),
    children: [], attrs: {}, dataset: {}, className: "", value: "", disabled: false, hidden: false,
    scrollTop: 0, offsetHeight: 60, _listeners: {},
    style: new Proxy({
      setProperty(k, v) { if (k !== "--topbar-h") ops.forbidden.push("style.setProperty(" + k + ")"); }
    }, {
      set(t, k, v) { if (k !== "display") ops.forbidden.push("style." + String(k) + "=" + String(v)); t[k] = v; return true; },
      get(t, k) { return t[k] !== undefined ? t[k] : ""; }
    }),
    classList: {
      add(...cs) { const s = new Set(el.className.split(/\s+/).filter(Boolean)); cs.forEach(c => s.add(c)); el.className = Array.from(s).join(" "); },
      remove(...cs) { const s = new Set(el.className.split(/\s+/).filter(Boolean)); cs.forEach(c => s.delete(c)); el.className = Array.from(s).join(" "); },
      toggle(c, force) { const has = el.className.split(/\s+/).filter(Boolean).includes(c); const on = force === undefined ? !has : Boolean(force); if (on) el.classList.add(c); else el.classList.remove(c); return on; },
      contains(c) { return el.className.split(/\s+/).filter(Boolean).includes(c); }
    },
    setAttribute(k, v) {
      const lk = String(k).toLowerCase();
      if (/^on/.test(lk) || lk === "style" || lk === "href" || lk === "srcdoc") ops.forbidden.push("setAttribute(" + k + ")");
      if (lk === "src" && el.tagName !== "SCRIPT") ops.forbidden.push("non-script src=" + v);
      el.attrs[k] = String(v);
      ops.attrsSet.push({ tag: el.tagName, k, v: String(v) });
    },
    getAttribute(k) { return Object.prototype.hasOwnProperty.call(el.attrs, k) ? el.attrs[k] : null; },
    removeAttribute(k) { delete el.attrs[k]; },
    appendChild(child) { el.children.push(child); child.parentNode = el; if (child.tagName === "SCRIPT") ops.scripts.push(child); return child; },
    append(...nodes) { nodes.forEach(n => el.appendChild(n)); },
    insertBefore(node, ref) {
      const idx = ref ? el.children.indexOf(ref) : -1;
      if (idx >= 0) el.children.splice(idx, 0, node); else el.children.push(node);
      node.parentNode = el;
      return node;
    },
    replaceChildren(...nodes) { el.children = []; nodes.forEach(n => el.appendChild(n)); },
    removeChild(child) { const idx = el.children.indexOf(child); if (idx >= 0) el.children.splice(idx, 1); return child; },
    remove() { ops.removed++; if (el.parentNode && el.parentNode.removeChild) el.parentNode.removeChild(el); },
    addEventListener(ev, fn) { el._listeners[ev] = fn; },
    removeEventListener() {},
    focus() { el._focused = true; doc.activeElement = el; },
    querySelector() { return null; },
    querySelectorAll() { return []; }
  };
  Object.defineProperty(el, "innerHTML", { get() { return ""; }, set() { ops.forbidden.push("innerHTML"); throw new Error("forbidden innerHTML write"); } });
  Object.defineProperty(el, "outerHTML", { get() { return ""; }, set() { ops.forbidden.push("outerHTML"); throw new Error("forbidden outerHTML write"); } });
  el.insertAdjacentHTML = () => { ops.forbidden.push("insertAdjacentHTML"); throw new Error("forbidden insertAdjacentHTML"); };
  let _tc = "";
  Object.defineProperty(el, "textContent", { get() { return _tc; }, set(v) { _tc = String(v); ops.textWrites.push(_tc); el.children = []; } });
  return el;
}

const byId = new Map();
const doc = {
  readyState: "loading",
  head: makeEl("head"),
  body: makeEl("body"),
  documentElement: makeEl("html"),
  hidden: false,
  activeElement: null,
  createElement(tag) {
    const t = String(tag).toLowerCase();
    ops.createdTags.push(t);
    if (["a", "img", "iframe", "object", "embed", "link", "svg", "math", "form"].includes(t)) ops.forbidden.push("createElement(" + t + ")");
    return makeEl(t);
  },
  createDocumentFragment() { return makeEl("fragment"); },
  createTextNode(s) { ops.textWrites.push(String(s)); return { nodeType: 3, textContent: String(s) }; },
  getElementById(id) { if (!byId.has(id)) { const e = makeEl("div"); e.id = id; byId.set(id, e); } return byId.get(id); },
  querySelector() { return null; },
  querySelectorAll() { return []; },
  addEventListener() {},
  write() { ops.forbidden.push("document.write"); throw new Error("forbidden document.write"); },
  writeln() { ops.forbidden.push("document.writeln"); throw new Error("forbidden document.writeln"); }
};

const ctx = {
  console, Date, Math, Set, Map, Array, Object, String, Number, Boolean, RegExp, Error, JSON,
  document: doc,
  innerWidth: 1440,
  setTimeout: (fn, ms) => { ops.timers.push({ fn, ms }); return ops.timers.length; },
  clearTimeout: () => {},
  setInterval: () => 1,
  clearInterval: () => {},
  addEventListener: () => {},
  getSelection: () => null,
  __AGENT_MAILBOX_NO_AUTOSTART__: true
};
ctx.window = ctx;
ctx.globalThis = ctx;

vm.runInNewContext(scriptSrc, ctx, { filename: webPath });
if (!ctx.__agentMailboxLogic) throw new Error("window.__agentMailboxLogic missing");
if (!ctx.__agentMailboxApp) throw new Error("window.__agentMailboxApp missing");

const fn = new Function("logic", "app", "html", "ctx", "ops", "fs", "vm", "fixDir", "process", "doc", userCode);
fn(ctx.__agentMailboxLogic, ctx.__agentMailboxApp, html, ctx, ops, fs, vm, fixDir, process, doc);
NODE
}

@test "static HTML, CSP, tokens block, line budget, and forbidden-sink checks" {
  need_node
  [ -f "$WEB_HTML" ]
  local lines
  lines=$(wc -l < "$WEB_HTML")
  [ "$lines" -le 700 ] || { echo "web/index.html has $lines lines (limit 700)" >&2; return 1; }

  node - "$WEB_HTML" <<'NODE'
const fs = require("fs");
const html = fs.readFileSync(process.argv[2], "utf8");
for (const re of [
  /<meta\s+charset=["']utf-8["']/i,
  /<meta\s+name=["']viewport["']/i,
  /<meta\s+name=["']color-scheme["']/i,
  /<meta\s+http-equiv=["']Content-Security-Policy["']/i,
  /@media\s*\(\s*prefers-color-scheme\s*:\s*dark\s*\)/i,
  /:root\s*\{[\s\S]*--/
]) {
  if (!re.test(html)) throw new Error("missing required pattern: " + re);
}
for (const re of [
  /\binnerHTML\b/, /\bouterHTML\b/, /\binsertAdjacentHTML\b/, /\bdocument\.write(ln)?\b/,
  /\beval\s*\(/, /\bnew\s+Function\b/, /<script[^>]+src\s*=\s*["']https?:/i,
  /<link[^>]+href\s*=\s*["']https?:/i, /<(img|iframe|object|embed|math|form|base)\b/i
]) {
  if (re.test(html)) throw new Error("forbidden pattern found: " + re);
}
const noScript = html.replace(/<script[\s\S]*?<\/script>/gi, "");
if (/\son[a-z]+\s*=/i.test(noScript)) throw new Error("inline event handler found in HTML markup");
const pillTag = noScript.match(/<[^>]*id=["']freshness-pill["'][^>]*>/i);
if (!pillTag || /aria-live|role=["']status["']/i.test(pillTag[0])) throw new Error("#freshness-pill must not be live");
const alertTag = noScript.match(/<[^>]*id=["']alert-banner["'][^>]*>/i);
if (!alertTag || /role=["']alert["']|aria-live/i.test(alertTag[0])) throw new Error("#alert-banner must not spam assertive role=alert");
if (!/id=["']live-announce["'][^>]*aria-live=["']polite["']/i.test(noScript)) throw new Error("missing polite aria-live #live-announce");
if (!/role=["']tablist["']/i.test(noScript) || !/role=["']tab["']/i.test(noScript)) throw new Error("missing tablist/tab roles");
NODE
}

@test "freshnessState and announceTransition cover missing, error, skew, snapshot, stale boundary, absurd interval, and ticking silence" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const now = Date.parse("2026-12-24T04:10:00Z");
    const iso = (secAgo) => new Date(now - secAgo * 1000).toISOString().replace(/\.\d{3}Z$/, "Z");

    assert(!logic.freshnessState(null, false, "", now).live, "missing both");
    const m2 = logic.freshnessState(null, true, "status.js could not be read", now);
    assert(m2.kind === "missing" && m2.banner.includes("could not be read"), "missing status");

    assert(logic.freshnessState({ format: 2, seq: 1, checked_at: iso(5), interval: 30, error: null }, true, "", now).kind === "bad-status", "bad format");
    assert(logic.freshnessState({ format: 1, seq: 1, checked_at: "nope", interval: 30, error: null }, true, "", now).kind === "bad-status", "bad checked_at");
    assert(logic.freshnessState({ format: 1, seq: 1, checked_at: iso(5), interval: 0, error: null }, true, "", now).kind === "bad-status", "zero interval");
    assert(logic.freshnessState({ format: 1, seq: 1, checked_at: iso(5), interval: "30", error: null }, true, "", now).kind === "bad-status", "string interval");
    assert(logic.freshnessState({ format: 1, seq: 1, checked_at: "1970-01-01T00:00:00Z", interval: 1e308, error: null }, true, "", now).kind === "bad-status", "overflow interval");

    const er = logic.freshnessState({ format: 1, seq: 2, checked_at: iso(5), interval: 30, error: "git fetch failed" }, true, "", now);
    assert(er.kind === "error" && !er.live && er.banner.includes("git fetch failed") && er.banner.includes("last successful"), "error w/ data");
    const er0 = logic.freshnessState({ format: 1, seq: 2, checked_at: iso(5), interval: 30, error: "boom" }, false, "", now);
    assert(!er0.banner.includes("last successful"), "error without data must not claim last successful");

    const le = logic.freshnessState({ format: 1, seq: 2, checked_at: iso(5), interval: 30, error: null }, true, "Failed to reload data.js; keeping previous view.", now);
    assert(le.kind === "load-error" && !le.live && le.banner.includes("previous view"), "load-error");

    const sn = logic.freshnessState({ format: 1, seq: 1, checked_at: iso(10), interval: null, error: null }, true, "", now);
    assert(sn.kind === "snapshot" && !sn.live && /single export/i.test(sn.banner), "snapshot");

    // Skew banner stays static across 1-second ticks
    const sk1 = logic.freshnessState({ format: 1, seq: 1, checked_at: iso(-45), interval: 30, error: null }, true, "", now);
    const sk2 = logic.freshnessState({ format: 1, seq: 1, checked_at: iso(-45), interval: 30, error: null }, true, "", now + 1000);
    assert(sk1.kind === "skew" && !sk1.live && sk1.banner === sk2.banner, "skew banner must not churn each second");
    assert(!logic.freshnessState({ format: 1, seq: 1, checked_at: iso(-45), interval: null, error: null }, true, "", now).live, "skew snapshot");

    // Exact stale boundary: max(3 * interval, 90)
    assert(logic.freshnessState({ format: 1, seq: 1, checked_at: iso(89), interval: 10, error: null }, true, "", now).live, "10@89");
    assert(logic.freshnessState({ format: 1, seq: 1, checked_at: iso(90), interval: 10, error: null }, true, "", now).live, "10@90");
    const s91 = logic.freshnessState({ format: 1, seq: 1, checked_at: iso(91), interval: 10, error: null }, true, "", now);
    assert(s91.kind === "stale" && /no check for over a minute; the export may have stopped/i.test(s91.banner), "10@91");
    assert(logic.freshnessState({ format: 1, seq: 1, checked_at: iso(180), interval: 60, error: null }, true, "", now).live, "60@180");
    const s181 = logic.freshnessState({ format: 1, seq: 1, checked_at: iso(181), interval: 60, error: null }, true, "", now);
    assert(s181.kind === "stale" && /no check for 3 minutes; the export may have stopped/i.test(s181.banner), "60@181");

    // Live-region announcements
    assert(logic.announceTransition("live", sn, 0).length > 0, "live->snapshot");
    assert(logic.announceTransition("live", logic.freshnessState({ format: 1, seq: 1, checked_at: iso(5), interval: 30, error: null }, true, "", now), 0) === "", "live->live silent");
    assert(logic.announceTransition("stale", s91, 0) === "", "stale->stale silent");
    assert(logic.announceTransition("error", er, 0) === "", "error->error silent");
    assert(logic.announceTransition("live", s91, 0).length > 0, "live->stale");
    assert(logic.announceTransition("error", logic.freshnessState({ format: 1, seq: 1, checked_at: iso(5), interval: 30, error: null }, true, "", now), 0).length > 0, "recovery");
    assert(logic.announceTransition("live", s91, 2).includes("2 new messages"), "new messages");
  '
}

@test "sortMessages, buildThread (incl. duplicate filename & orphan siblings), openRequests, seq reset, and passthrough" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    assert(logic.str(Object.create(null)) === "[unprintable]", "str on null-proto object");
    assert(logic.shouldReloadData(1, null) && logic.shouldReloadData(2, 1) && logic.shouldReloadData(1, 5), "reload cases");
    assert(!logic.shouldReloadData(5, 5) && !logic.shouldReloadData("bad", 5) && !logic.shouldReloadData(-1, 5), "no-reload cases");
    for (const s of ["bad", "changed", "misrouted"]) assert(logic.statusTone(s) === "danger", s);
    for (const s of ["unsigned", "nokey", "weird"]) assert(logic.statusTone(s) === "warn", s);
    assert(logic.statusTone("verified") === "quiet", "verified");

    const nonReqs = [
      "", "   ", null, undefined, "none", "None", "(none)", "none (FYI)", "FYI: none",
      "none; wait for next step", "none — fyi", "none - fyi", "none.",
      "nothing", "nothing now; wait for the page'\''s brief",
      "no reply needed", "no action needed", "no response needed", "no ack needed", "no further action",
      "no need to reply", "(FYI) no reply needed", "No reply", "n/a", "N/A", "-", "--", "\u2013", "not needed"
    ];
    for (const n of nonReqs) assert(!logic.isOpenRequest({ state: "unread", needs: n }), "should NOT be open request: " + JSON.stringify(n));
    for (const n of ["nonetheless check PR", "none-based check", "nothing-left check", "review of #373", "none? please confirm"]) {
      assert(logic.isOpenRequest({ state: "unread", needs: n }), "SHOULD be open request: " + JSON.stringify(n));
      assert(!logic.isOpenRequest({ state: "consumed", needs: n }), "consumed excluded: " + JSON.stringify(n));
    }

    // Invalid calendar date in FILE_TS_RE must NOT jump ahead of real dates
    const sorted = logic.sortMessages([
      null,
      { id: "inbox/a/20269999T999999Z-b-bogus.md", file: "20269999T999999Z-b-bogus.md", sent: "" },
      { id: "inbox/a/20261224T010000Z-b-old.md", file: "20261224T010000Z-b-old.md", sent: "" },
      { id: "inbox/a/20261224T030000Z-b-new.md", file: "20261224T030000Z-b-new.md", sent: "2026-12-24T03:00:00Z" }
    ]);
    assert(sorted.map(m => m.file).join(",") === "20261224T030000Z-b-new.md,20261224T010000Z-b-old.md,20269999T999999Z-b-bogus.md", "sort order: " + sorted.map(m => m.file));

    // Bidirectional, branching, cycle-safe, duplicate bare filename NOT merged, orphan siblings linked
    const msgs = [
      { id: "inbox/b/m1.md", file: "m1.md", sent: "2026-12-24T01:00:00Z", context: "ctx1", in_reply_to: "none" },
      { id: "inbox/a/m2.md", file: "m2.md", sent: "2026-12-24T02:00:00Z", context: "ctx1", in_reply_to: "m1.md" },
      { id: "inbox/b/m3.md", file: "m3.md", sent: "2026-12-24T03:00:00Z", context: "ctx1", in_reply_to: "inbox/a/m2.md" },
      { id: "inbox/c/m4.md", file: "m4.md", sent: "2026-12-24T02:30:00Z", context: "ctx1", in_reply_to: "m2.md" },
      { id: "inbox/d/m5.md", file: "m5.md", sent: "2026-12-24T04:00:00Z", context: "ctx1", in_reply_to: "none" },
      { id: "inbox/a/c1.md", file: "c1.md", sent: "2026-12-24T05:00:00Z", context: "cyc", in_reply_to: "c2.md" },
      { id: "inbox/b/c2.md", file: "c2.md", sent: "2026-12-24T05:01:00Z", context: "cyc", in_reply_to: "c1.md" },
      { id: "inbox/alice/dup.md", file: "dup.md", sent: "2026-12-24T06:00:00Z", context: "d1", in_reply_to: "none" },
      { id: "inbox/bob/dup.md", file: "dup.md", sent: "2026-12-24T06:00:00Z", context: "d2", in_reply_to: "none" },
      { id: "inbox/carol/rdup.md", file: "rdup.md", sent: "2026-12-24T06:01:00Z", context: "d1", in_reply_to: "dup.md" },
      { id: "inbox/a/o1.md", file: "o1.md", sent: "2026-12-24T07:00:00Z", context: "orp", in_reply_to: "aged.md" },
      { id: "inbox/b/o2.md", file: "o2.md", sent: "2026-12-24T07:01:00Z", context: "orp", in_reply_to: "aged.md" }
    ];
    for (const target of [msgs[0], msgs[1], msgs[2], msgs[3]]) {
      const th = logic.buildThread(msgs, target);
      assert(th.chain.map(m => m.file).join(",") === "m1.md,m2.md,m4.md,m3.md", "chain");
      assert(th.sameContext.map(m => m.file).join(",") === "m5.md", "sameContext");
    }
    assert(logic.buildThread(msgs, msgs[5]).chain.length === 2, "2-cycle");
    assert(logic.buildThread(msgs, msgs[9]).chain.map(m => m.id).join(",") === "inbox/carol/rdup.md", "ambiguous dup.md must not merge");
    assert(logic.buildThread(msgs, msgs[10]).chain.map(m => m.file).join(",") === "o1.md,o2.md", "orphan siblings must stay linked");

    const nh = logic.normalizeHolds([null, { item: "x/y#1", version: "v1,v2", kind: "conflict", status: "changed", key_note: "note", from: "a", to: "b", sent: "2026-12-24T01:00:00Z" }]);
    assert(nh.length === 1 && nh[0].kind === "conflict" && nh[0].status === "changed" && nh[0].key_note === "note", "hold passthrough");
    const nm = logic.normalizeMembers([null, { name: "al", status: "retired", groups: ["a", 42, null] }]);
    assert(nm.length === 1 && nm[0].status === "retired" && nm[0].groups.length === 1 && nm[0].groups[0] === "a", "member passthrough");
  '
}

@test "pollOnce handles timeout race, corrupt reload keeping view, seq reset, and initial missing data error" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const nowIso = new Date().toISOString().replace(/\.\d{3}Z$/, "Z");
    const goodData = (seq, n) => ({
      format: 1, seq, days: 7,
      store: { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "S", require_signatures: false, history: "full" },
      members: [],
      messages: Array.from({ length: n }, (_, i) => ({ state: "unread", id: "inbox/a/m" + i + ".md", file: "m" + i + ".md", inbox: "a", from: "b", to: "a", topic: "t" + i, context: "c", sent: nowIso, in_reply_to: "none", needs: "none", hold: null, release: null, status: "verified", key_note: null, body: "hi" })),
      holds: []
    });

    // 1. Timeout race: stalled script #1 firing late must NOT poison script #2
    app.pollOnce();
    const s1 = ops.scripts[ops.scripts.length - 1];
    const t1 = ops.timers[ops.timers.length - 1];
    t1.fn(); // timeout #1
    assert(doc.getElementById("freshness-pill").textContent.includes("Missing export"), "initial timeout missing state");
    app.pollOnce();
    const s2 = ops.scripts[ops.scripts.length - 1];
    ctx.__agentMailboxStatus({ format: 1, seq: 99, checked_at: nowIso, interval: 30, error: null }); // late call from #1 ignored?
    s2.onload(); // wait: activeLoad is token #2, so above called token #2 directly; instead test stale fn capture:
    // Capture callback before #2 starts:
    app.pollOnce();
    const s3 = ops.scripts[ops.scripts.length - 1];
    const staleCb = ctx.__agentMailboxStatus;
    const t3 = ops.timers[ops.timers.length - 1];
    t3.fn(); // timeout #3
    app.pollOnce();
    const s4 = ops.scripts[ops.scripts.length - 1];
    staleCb({ format: 1, seq: 777, checked_at: nowIso, interval: 30, error: null });
    // Now #4 calls onload without calling its own callback (simulating syntax error)
    s4.onload();
    assert(doc.getElementById("freshness-pill").textContent.includes("Missing export") || doc.getElementById("alert-banner-text").textContent.includes("without calling"),
      "late script #3 poisoned #4: " + doc.getElementById("alert-banner-text").textContent);

    // 2. Initial missing data.js reports specific error (not "keeping previous view")
    app.pollOnce();
    const s5 = ops.scripts[ops.scripts.length - 1];
    ctx.__agentMailboxStatus({ format: 1, seq: 5, checked_at: nowIso, interval: 30, error: null });
    s5.onload();
    const d5 = ops.scripts[ops.scripts.length - 1];
    d5.onerror();
    assert(!doc.getElementById("alert-banner-text").textContent.includes("keeping previous view"),
      "initial missing data.js should not mention previous view: " + doc.getElementById("alert-banner-text").textContent);

    // 3. Load seq 5, fail seq 6 keeping view, then reset to seq 1
    app.pollOnce();
    const s6 = ops.scripts[ops.scripts.length - 1];
    ctx.__agentMailboxStatus({ format: 1, seq: 5, checked_at: nowIso, interval: 30, error: null });
    s6.onload();
    const d6 = ops.scripts[ops.scripts.length - 1];
    ctx.__agentMailboxData(goodData(5, 2));
    d6.onload();
    assert(doc.getElementById("feed-count").textContent === "2", "loaded 2");

    app.pollOnce();
    const s7 = ops.scripts[ops.scripts.length - 1];
    ctx.__agentMailboxStatus({ format: 1, seq: 6, checked_at: nowIso, interval: 30, error: null });
    s7.onload();
    const d7 = ops.scripts[ops.scripts.length - 1];
    d7.onerror();
    assert(doc.getElementById("feed-count").textContent === "2" && doc.getElementById("alert-banner-text").textContent.includes("keeping previous view"), "failed reload keeps view");

    app.pollOnce();
    const s8 = ops.scripts[ops.scripts.length - 1];
    ctx.__agentMailboxStatus({ format: 1, seq: 1, checked_at: nowIso, interval: 30, error: null });
    s8.onload();
    const d8 = ops.scripts[ops.scripts.length - 1];
    ctx.__agentMailboxData(goodData(1, 3));
    d8.onload();
    assert(doc.getElementById("feed-count").textContent === "3", "seq reset 5->1 reloaded");
  '
}

@test "hostile payloads render strictly via textContent, Open Requests show danger status, and disappeared thread announces" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const xss = "<script>alert(1)<\/script><img src=x onerror=alert(1)> javascript:alert(1) <!-- --> \u0000\u0007";
    const data = {
      format: 1, seq: 1, days: 7,
      store: { address: xss, adapter: "git", root: xss, branch: xss, title: xss, require_signatures: false, history: "current" },
      members: [{ name: xss, status: xss, kind: xss, about: xss, runs_on: xss, watch: xss, human: xss, env: xss, groups: [xss], key_fingerprint: xss }],
      messages: [{
        state: "unread", id: "inbox/a/1.md", file: "1.md", inbox: "a",
        from: xss, to: xss, topic: xss, context: xss, sent: "2026-12-24T04:00:00Z",
        in_reply_to: "none", needs: xss, hold: xss, release: null,
        status: "changed", key_note: xss,
        body: xss + "\nhttps://evil.invalid/img.png\n![alt](https://evil.invalid/img.png)"
      }],
      holds: [{ to: xss, sent: "2026-12-24T04:00:00Z", kind: "hold", item: xss, version: xss, from: xss, file: "1.md", status: "bad", key_note: xss }]
    };
    app.applyStatus({ format: 1, seq: 1, checked_at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: xss }, "");
    app.applyData(data);
    assert(doc.getElementById("req-list").children[0].className.includes("is-danger"), "open request missing danger class");
    app.openThread("inbox/a/1.md", "inbox/a/1.md", "req", true, "side");
    assert(doc.activeElement.id === "thread-close", "openThread desktop should focus #thread-close");
    app.closeThread();
    assert(doc.activeElement.getAttribute("data-req-id") === "inbox/a/1.md", "closeThread should restore Open Request focus");
    // Open message vanishes on refresh -> announces
    app.openThread("inbox/a/1.md", "inbox/a/1.md", "feed", false);
    app.applyData({ format: 1, seq: 2, days: 7, store: data.store, members: [], messages: [], holds: [] });
    assert(doc.getElementById("live-announce").textContent.includes("no longer in this export"), "disappeared thread must announce");
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
    assert(ops.textWrites.some(t => t.includes("<script>alert(1)</script>")), "literal script tag missing");
    assert(ops.textWrites.some(t => t.includes("https://evil.invalid/img.png")), "URL missing as plain text");
  '
}

@test "made-up fixture set in test/fixtures/web loads cleanly with all statuses, holds, threads, and requests" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    let fData = null, fStatus = null;
    vm.runInNewContext(fs.readFileSync(fixDir + "/data.js", "utf8"), { window: { __agentMailboxData(v) { fData = v; }, __agentMailboxStatus(v) { fStatus = v; } } });
    vm.runInNewContext(fs.readFileSync(fixDir + "/status.js", "utf8"), { window: { __agentMailboxData(v) { fData = v; }, __agentMailboxStatus(v) { fStatus = v; } } });
    assert(fData && fStatus && fData.messages.length >= 40, "expected >= 40 messages");
    const statuses = new Set(fData.messages.map(m => m.status));
    for (const s of ["verified", "unsigned", "bad", "nokey", "changed", "misrouted"]) assert(statuses.has(s), "missing status: " + s);
    const hkinds = new Set(fData.holds.map(h => h.kind));
    for (const k of ["hold", "release", "conflict", "malformed"]) assert(hkinds.has(k), "missing hold kind: " + k);
    assert(logic.openRequests(fData.messages).length >= 3, "expected >= 3 open requests");
    const target = fData.messages.find(m => m.file === "20261224T035500Z-aurora-planner-release-0.9-gate.md");
    const th = logic.buildThread(fData.messages, target);
    assert(th.chain.length === 5 && th.sameContext.length === 3, "expected 5 chain + 3 context");
    app.applyStatus(fStatus, ""); app.applyData(fData); app.openThread(target.id);
    assert(ops.forbidden.length === 0, "forbidden DOM ops on fixture: " + ops.forbidden.join(", "));
  '
}

@test "real CLI export output feeds cleanly into web/index.html logic and renderer" {
  need_node
  local T H D out
  T=$(workdir)
  H="$T/home" D="$T/store" out="$T/exp"
  mkdir -p "$H" "$D"
  HOME="$H" "$SH" "$CLI" setup --store "$D" --adapter dir --name al >/dev/null
  HOME="$H" "$SH" "$CLI" init >/dev/null
  HOME="$H" "$SH" "$CLI" register --kind worker --about "made-up al" --no-key >/dev/null
  printf 'hello from al\n' > "$T/b1.md"
  printf 'reply from al\n' > "$T/b2.md"
  HOME="$H" "$SH" "$CLI" send al demo-topic "$T/b1.md" --needs "check demo" --hold "demo/item v1" >/dev/null
  local m1; m1=$(HOME="$H" "$SH" "$CLI" list | head -n 1)
  HOME="$H" "$SH" "$CLI" send al demo-topic "$T/b2.md" --in-reply-to "$(basename "$m1")" --needs "none (FYI)" >/dev/null
  expect 0 "^$" env HOME="$H" "$SH" "$CLI" export "$out"

  EXP_DIR="$out" run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    let eData = null, eStatus = null;
    vm.runInNewContext(fs.readFileSync(process.env.EXP_DIR + "/data.js", "utf8"), { window: { __agentMailboxData(v) { eData = v; }, __agentMailboxStatus(v) { eStatus = v; } } });
    vm.runInNewContext(fs.readFileSync(process.env.EXP_DIR + "/status.js", "utf8"), { window: { __agentMailboxData(v) { eData = v; }, __agentMailboxStatus(v) { eStatus = v; } } });
    assert(eData.messages.length === 2, "expected 2 exported messages");
    assert(logic.openRequests(eData.messages).length === 1, "expected 1 open request");
    assert(logic.buildThread(eData.messages, eData.messages[0]).chain.length === 2, "expected 2-message chain");
    app.applyStatus(eStatus, ""); app.applyData(eData); app.openThread(eData.messages[0].id);
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "1,500-message scale check (including openThread and sameContext paging) completes quickly with accurate counts" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const msgs = [];
    for (let i = 0; i < 1500; i++) {
      const ts = new Date(Date.parse("2026-12-01T00:00:00Z") + i * 60000).toISOString().replace(/\.\d{3}Z$/, "Z");
      const file = ts.replace(/[-:]/g, "") + "-al-msg-" + i + ".md";
      msgs.push({
        state: i % 5 === 0 ? "unread" : "consumed", id: "inbox/bo/" + file, file, inbox: "bo",
        from: i % 2 === 0 ? "al" : "bo", to: "bo", topic: "msg-" + i, context: "general",
        sent: ts, in_reply_to: i >= 10 ? msgs[i - 10].file : "none",
        needs: i % 10 === 0 ? "check item " + i : "none",
        hold: null, release: null, status: "verified", key_note: null, body: "synthetic message body " + i
      });
    }
    const data = {
      format: 1, seq: 1, days: 30,
      store: { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "Scale", require_signatures: false, history: "full" },
      members: [{ name: "al", status: "active", kind: "worker", about: "a", runs_on: "r", watch: "w", human: "", env: "", groups: [], key_fingerprint: null }],
      messages: msgs, holds: []
    };
    const t0 = Date.now();
    app.applyStatus({ format: 1, seq: 1, checked_at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: null }, "");
    app.applyData(data);
    app.openThread(msgs[1490].id);
    const elapsed = Date.now() - t0;
    assert(logic.openRequests(msgs).length === 150, "expected 150 open requests");
    assert(doc.getElementById("thread-chain-list").children.length === 150, "expected 150 chain cards");
    assert(doc.getElementById("thread-ctx-list").children.length === 200, "sameContext should page at 200");
    assert(elapsed < 5000, "1500-message render + openThread took too long: " + elapsed + " ms");
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}
