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

const ops = { createdTags: [], attrsSet: [], textWrites: [], removed: 0, moved: 0, forbidden: [], scripts: [], timers: [] };
function makeEl(tag) {
  const el = {
    tagName: String(tag).toUpperCase(),
    children: [], attrs: {}, dataset: {}, className: "", value: "", disabled: false, hidden: false,
    scrollTop: 0, offsetHeight: 60, _listeners: {},
    style: new Proxy({
      setProperty(k, v) { if ((k !== "--topbar-h" && k !== "--band-h") || !/^\d+px$/.test(String(v))) ops.forbidden.push("style.setProperty(" + k + ")"); }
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
      const at = el.children.indexOf(node);
      if (at >= 0) { el.children.splice(at, 1); ops.moved++; if (doc.activeElement === node) doc.activeElement = null; }
      const idx = ref ? el.children.indexOf(ref) : -1;
      if (idx >= 0) el.children.splice(idx, 0, node); else el.children.push(node);
      node.parentNode = el;
      return node;
    },
    replaceChildren(...nodes) { el.children = []; nodes.forEach(n => el.appendChild(n)); },
    removeChild(child) { const idx = el.children.indexOf(child); if (idx >= 0) { el.children.splice(idx, 1); child.parentNode = null; } return child; },
    remove() { ops.removed++; if (el.parentNode && el.parentNode.removeChild) el.parentNode.removeChild(el); },
    addEventListener(ev, fn) { el._listeners[ev] = fn; },
    removeEventListener() {},
    focus() { el._focused = true; doc.activeElement = el; },
    contains(n) { while (n) { if (n === el) return true; n = n.parentNode; } return false; },
    querySelector() { return null; },
    querySelectorAll() { return []; }
  };
  Object.defineProperty(el, "lastChild", { get() { return el.children.length ? el.children[el.children.length - 1] : null; } });
  Object.defineProperty(el, "nextSibling", { get() { const p = el.parentNode; return (p && p.children[p.children.indexOf(el) + 1]) || null; } });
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

@test "static HTML, CSP, tokens block, and forbidden-sink checks" {
  need_node
  [ -f "$WEB_HTML" ]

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
const csp = (html.match(/http-equiv=["']Content-Security-Policy["'][^>]*content="([^"]*)"/i) || [])[1] || "";
if (!/^default-src 'none';/.test(csp) || /\*|https?:|unsafe-eval|connect-src/.test(csp)) throw new Error("the CSP must start from default-src 'none' and allow no network: " + csp);
const noScript = html.replace(/<script[\s\S]*?<\/script>/gi, "");
if (/\son[a-z]+\s*=/i.test(noScript)) throw new Error("inline event handler found in HTML markup");
const pillTag = noScript.match(/<[^>]*id=["']freshness-pill["'][^>]*>/i);
if (!pillTag || /aria-live|role=["']status["']/i.test(pillTag[0])) throw new Error("#freshness-pill must not be live");
const alertTag = noScript.match(/<[^>]*id=["']alert-banner["'][^>]*>/i);
if (!alertTag || /role=["']alert["']|aria-live/i.test(alertTag[0])) throw new Error("#alert-banner must not spam assertive role=alert");
if (!/id=["']live-announce["'][^>]*aria-live=["']polite["']/i.test(noScript)) throw new Error("missing polite aria-live #live-announce");
// The view switch is a labelled nav of toggle buttons; tab roles would need the whole tab pattern, so none are used.
if (/role=["']tab(list|panel)?["']/i.test(html)) throw new Error("tab roles without the full tab pattern");
const views = noScript.match(/<nav[^>]*aria-label=["']Views["'][^>]*>([\s\S]*?)<\/nav>/i);
if (!views || (views[1].match(/<button[^>]*aria-pressed=/gi) || []).length !== 3) throw new Error("view switch needs three aria-pressed buttons in a labelled nav");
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
    for (const seq of ["1", null, undefined, -1, 1.5]) assert(logic.freshnessState({ format: 1, seq, checked_at: iso(5), interval: 30, error: null }, true, "", now).kind === "bad-status", "bad seq " + seq);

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
      "", "   ", null, undefined, "none", "None", "(none)", "none (FYI)", "FYI: none", "none \u2014 fyi", "none - fyi", "none.",
      "nothing", "nothing now", "Nothing yet.", "nothing needed", "FYI", "fyi only", "FYI, no reply needed",
      "no reply needed", "no action needed", "no response needed", "no ack needed", "no further action", "no further action needed",
      "no need", "no need to reply", "(FYI) no reply needed", "No reply", "no reply is needed", "n/a", "N/A", "-", "--", "\u2013", "not needed"
    ];
    for (const n of nonReqs) assert(!logic.isOpenRequest({ state: "unread", needs: n }), "should NOT be open request: " + JSON.stringify(n));
    // Anything that says more than "nothing" is shown, conditions included
    const t0 = Date.now(); assert(!logic.isNonRequestText("none" + " ".repeat(300000) + "x") && Date.now() - t0 < 1000, "a very long needs line is quick");
    for (const n of ["nonetheless check PR", "none-based check", "nothing-left check", "review of #373", "none? please confirm",
      "none of the integration tests pass; please look today", "no response from the deploy box since 14:00; please restart it",
      "nothing works after the upgrade, please roll back", "No reply needed unless the build fails; then re-run it",
      "none, but tell me if you disagree by 5 pm", "None: approve or reject by noon", "no action until Friday, then merge #12",
      "no ack received, please confirm you got the key", "none; wait for next step", "none (reply only on breakage)", "FYI: please review", "fyi, the build is red - fix it"]) {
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
      { id: "inbox/b/m1.md", file: "m1.md", from: "a", inbox: "b", sent: "2026-12-24T01:00:00Z", context: "ctx1", in_reply_to: "none" },
      { id: "inbox/a/m2.md", file: "m2.md", from: "b", inbox: "a", sent: "2026-12-24T02:00:00Z", context: "ctx1", in_reply_to: "m1.md" },
      { id: "inbox/b/m3.md", file: "m3.md", sent: "2026-12-24T03:00:00Z", context: "ctx1", in_reply_to: "inbox/a/m2.md" },
      { id: "inbox/a/m4.md", file: "m4.md", from: "b", inbox: "a", sent: "2026-12-24T02:30:00Z", context: "ctx1", in_reply_to: "m2.md" },
      { id: "inbox/d/m5.md", file: "m5.md", sent: "2026-12-24T04:00:00Z", context: "ctx1", in_reply_to: "none" },
      { id: "inbox/a/c1.md", file: "c1.md", from: "b", inbox: "a", sent: "2026-12-24T05:00:00Z", context: "cyc", in_reply_to: "c2.md" },
      { id: "inbox/b/c2.md", file: "c2.md", from: "a", inbox: "b", sent: "2026-12-24T05:01:00Z", context: "cyc", in_reply_to: "c1.md" },
      { id: "inbox/alice/dup.md", file: "dup.md", sent: "2026-12-24T06:00:00Z", context: "d1", in_reply_to: "none" },
      { id: "inbox/bob/dup.md", file: "dup.md", sent: "2026-12-24T06:00:00Z", context: "d2", in_reply_to: "none" },
      { id: "inbox/carol/rdup.md", file: "rdup.md", sent: "2026-12-24T06:01:00Z", context: "d1", in_reply_to: "dup.md" },
      { id: "inbox/a/o1.md", file: "o1.md", from: "b", inbox: "a", sent: "2026-12-24T07:00:00Z", context: "orp", in_reply_to: "aged.md" },
      { id: "inbox/b/o2.md", file: "o2.md", from: "a", inbox: "b", sent: "2026-12-24T07:01:00Z", context: "orp", in_reply_to: "aged.md" }
    ];
    for (const target of [msgs[0], msgs[1], msgs[2], msgs[3]]) {
      const th = logic.buildThread(msgs, target);
      assert(th.chain.map(m => m.file).join(",") === "m1.md,m2.md,m4.md,m3.md", "chain");
      assert(th.sameContext.map(m => m.file).join(",") === "m5.md", "sameContext");
    }
    assert(logic.buildThread(msgs, msgs[5]).chain.length === 2, "2-cycle");
    assert(logic.buildThread(msgs, msgs[9]).chain.map(m => m.id).join(",") === "inbox/carol/rdup.md", "ambiguous dup.md must not merge");
    // One note sent to two agents in one second has one file name in two inboxes: a reply belongs to the copy of the agent that sent it
    const two = [
      { id: "inbox/carol/n.md", file: "n.md", inbox: "carol", from: "al", sent: "2026-12-24T06:00:00Z", in_reply_to: "none" },
      { id: "inbox/dave/n.md", file: "n.md", inbox: "dave", from: "al", sent: "2026-12-24T06:00:00Z", in_reply_to: "none" },
      { id: "inbox/al/rc.md", file: "rc.md", inbox: "al", from: "carol", sent: "2026-12-24T06:01:00Z", in_reply_to: "n.md" },
      { id: "inbox/al/rd.md", file: "rd.md", inbox: "al", from: "dave", sent: "2026-12-24T06:02:00Z", in_reply_to: "n.md" }
    ];
    for (const [t, want] of [[0, "carol/n,al/rc"], [2, "carol/n,al/rc"], [1, "dave/n,al/rd"], [3, "dave/n,al/rd"]])
      assert(logic.buildThread(two, two[t]).chain.map(m => m.id.slice(6, -3)).join(",") === want, "thread of copy " + t + ": " + logic.buildThread(two, two[t]).chain.map(m => m.id));
    assert(logic.buildThread(msgs, msgs[10]).chain.map(m => m.file).join(",") === "o1.md,o2.md", "orphan siblings must stay linked");

    // On a store that keeps no consumed mail only one copy may be left: an answer never joins the copy of another agent
    const ids = (list, t) => logic.buildThread(list, t).chain.map(m => m.id.slice(6, -3)).join(",");
    assert(ids([two[0], two[3]], two[3]) === "al/rd" && ids([two[0], two[3]], two[0]) === "carol/n", "dave answered a copy that is gone");
    assert(ids([two[2], two[3]], two[2]) === "al/rc", "two answers to two notes that are gone stay apart");
    assert(ids([two[1], two[2], two[3]], two[1]) === "dave/n,al/rd", "only the answer of dave joins the copy of dave");
    // The sender following up on their own note to the same agent
    const fu = { id: "inbox/dave/fu.md", file: "fu.md", inbox: "dave", from: "al", sent: "2026-12-24T06:03:00Z", in_reply_to: "n.md" };
    assert(ids(two.concat(fu), fu) === "dave/n,al/rd,dave/fu", "follow-up: " + ids(two.concat(fu), fu));
    assert(ids([two[0], two[3], fu], fu) === "al/rd,dave/fu", "dave answered and his copy is gone: the follow-up goes with his answer, not with the copy of carol: " + ids([two[0], two[3], fu], fu));
    // Somebody else brought in: which note is meant is not certain, so it is listed with the context instead
    const third = { id: "inbox/dave/t.md", file: "t.md", inbox: "dave", from: "erin", sent: "2026-12-24T06:04:00Z", in_reply_to: "n.md" };
    assert(ids([two[0], two[1], third], third) === "dave/t", "third agent: " + ids([two[0], two[1], third], third));
    const fwd = { id: "inbox/erin/f.md", file: "f.md", inbox: "erin", from: "al", sent: "2026-12-24T06:05:00Z", in_reply_to: "n.md" };
    assert(ids([two[0], fwd], fwd) === "erin/f" && logic.buildThread([two[0], fwd], fwd).sameContext.length === 1, "passed on: not guessed");
    // ...also when its context is another: a linked message is always somewhere on the page, from both ends
    const far = Object.assign({}, fwd, { context: "other" });
    for (const [t, want] of [[far, "carol/n"], [two[0], "erin/f"]]) {
      const got = logic.buildThread([two[0], far, { id: "inbox/x/u.md", file: "", inbox: "x", from: "y", context: "third", in_reply_to: "none" }], t).sameContext.map(m => m.id.slice(6, -3)).join();
      assert(got === want, "linked across contexts: " + got);
    }
    // A note to everybody, herself included: her follow-up goes with the copy it was sent to, else with its answer, never with her own
    const all = ["al", "dave"].map(i => ({ id: "inbox/" + i + "/n.md", file: "n.md", inbox: i, from: "al", in_reply_to: "none" }));
    const ans = { id: "inbox/al/x.md", file: "x.md", inbox: "al", from: "dave", in_reply_to: "n.md" }, more = { id: "inbox/dave/y.md", file: "y.md", inbox: "dave", from: "al", in_reply_to: "n.md" };
    assert(ids(all.concat(ans, more), more) === "dave/n,al/x,dave/y", "to all: " + ids(all.concat(ans, more), more));
    assert(ids([all[0], ans, more], more) === "al/x,dave/y", "to all, consumed: " + ids([all[0], ans, more], more));
    // An answer in the same second comes after its message, whatever the names
    const same = [{ id: "inbox/z/q.md", file: "q.md", inbox: "z", from: "al", sent: "2026-12-24T06:00:00Z", in_reply_to: "none" },
      { id: "inbox/al/a.md", file: "a.md", inbox: "al", from: "z", sent: "2026-12-24T06:00:00Z", in_reply_to: "q.md" }];
    assert(ids(same, same[1]) === "z/q,al/a", "same second: " + ids(same, same[1]));

    const nh = logic.normalizeHolds([null, { item: "x/y#1", version: "v1,v2", kind: "conflict", status: "changed", key_note: "note", from: "a", to: "b", sent: "2026-12-24T01:00:00Z" }]);
    assert(nh.length === 1 && nh[0].kind === "conflict" && nh[0].status === "changed" && nh[0].key_note === "note", "hold passthrough");
    const nm = logic.normalizeMembers([null, { name: "al", status: "retired", groups: ["a", 42, null] }]);
    assert(nm.length === 1 && nm[0].status === "retired" && nm[0].groups.length === 1 && nm[0].groups[0] === "a", "member passthrough");
  '
}

@test "timeLabel, previewText and agentMark: friendly local times, one-line previews, stable agent marks" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const eq = (a, b) => { if (a !== b) throw new Error("got " + JSON.stringify(a) + ", want " + JSON.stringify(b)); };
    const at = (s) => Date.parse(s), now = at("2026-12-24T04:05:00Z");
    const la = { off: 480, h12: true }, utc24 = { off: 0, h12: false }, tokyo = { off: -540, h12: false };

    // 04:05Z is 8:05 PM on Dec 23 in a zone 8 hours behind UTC, and 13:05 on Dec 24 nine hours ahead
    eq(logic.timeLabel(at("2026-12-24T03:55:00Z"), now, "clock", la), "7:55 PM");
    eq(logic.timeLabel(at("2026-12-24T03:55:00Z"), now, "clock", utc24), "03:55");
    eq(logic.timeLabel(at("2026-12-23T08:00:00Z"), now, "clock", la), "12:00 AM");
    eq(logic.timeLabel(at("2026-12-23T20:07:00Z"), now, "clock", la), "12:07 PM");
    eq(logic.timeLabel(at("2026-12-24T03:55:00Z"), now, "day", la), "Today");
    eq(logic.timeLabel(at("2026-12-23T07:59:59Z"), now, "day", la), "Yesterday");
    eq(logic.timeLabel(at("2026-12-23T08:00:00Z"), now, "day", la), "Today");
    eq(logic.timeLabel(at("2026-12-23T07:59:59Z"), now, "day", tokyo), "Yesterday");
    eq(logic.timeLabel(at("2026-12-22T07:59:59Z"), now, "day", la), "Monday, December 21");
    eq(logic.timeLabel(at("2025-12-31T23:00:00Z"), now, "day", utc24), "Wednesday, December 31, 2025");
    eq(logic.timeLabel(at("2026-12-25T12:00:00Z"), now, "day", utc24), "Friday, December 25");
    eq(logic.timeLabel(at("2026-12-24T03:55:00Z"), now, "full", la), "Today, 7:55 PM");
    eq(logic.timeLabel(at("2026-12-23T03:55:00Z"), now, "full", la), "Yesterday, 7:55 PM");
    eq(logic.timeLabel(at("2026-12-16T14:00:00Z"), now, "full", la), "Wed, Dec 16, 6:00 AM");
    eq(logic.timeLabel(at("2025-03-09T14:00:00Z"), now, "full", utc24), "Sun, Mar 9, 2025, 14:00");
    eq(logic.timeLabel(at("2026-12-24T03:45:00Z"), now, "date", la), "Dec 23, 7:45 PM");
    eq(logic.timeLabel(at("2026-12-24T04:04:30Z"), now, "short", la), "just now");
    eq(logic.timeLabel(at("2026-12-24T03:55:00Z"), now, "short", la), "10 min ago");
    eq(logic.timeLabel(at("2026-12-24T03:05:00Z"), now, "short", la), "7:05 PM");
    eq(logic.timeLabel(at("2026-12-23T03:05:00Z"), now, "short", la), "Yesterday");
    eq(logic.timeLabel(at("2026-12-20T03:05:00Z"), now, "short", la), "Dec 19");
    eq(logic.timeLabel(at("2026-12-24T04:30:00Z"), now, "short", la), "8:30 PM");   // ahead of the clock: never "ago"
    for (const bad of [0, NaN, -5, Infinity, null, undefined, "2026"]) {
      eq(logic.timeLabel(bad, now, "day", la), "Undated");
      eq(logic.timeLabel(bad, now, "full", la), "(no date)");
    }
    assert(/^\d{1,2}:\d{2}( [AP]M)?$/.test(logic.timeLabel(now, now, "clock")), "clock in the local zone and style");

    eq(logic.previewText("  Line one.\n\n\tLine   two.  ", 80), "Line one. Line two.");
    eq(logic.previewText("", 80), ""); eq(logic.previewText(null, 80), "");
    eq(logic.previewText("abcdefghij", 10), "abcdefghij");
    eq(logic.previewText("abcdefghijk", 10), "abcdefghij\u2026");
    eq(logic.previewText("abcd efghijk", 5), "abcd\u2026");
    eq(logic.previewText("ab\ud83d\udce6cd", 3), "ab\u2026");                           // never half of a surrogate pair
    assert(logic.previewText("x".repeat(100000), 220).length === 221, "long body is cut");
    eq(logic.previewText("<b>hi</b>", 80), "<b>hi</b>");                                 // text in, text out

    const a = logic.agentMark("aurora-planner");
    eq(a.initials, "AP"); eq(logic.agentMark("aurora-planner").hue, a.hue);
    eq(logic.agentMark("al").initials, "AL"); eq(logic.agentMark("x").initials, "X");
    eq(logic.agentMark("claude_cloud.steward").initials, "CC");
    eq(logic.agentMark("").initials, "?"); eq(logic.agentMark(null).initials, "?"); eq(logic.agentMark("--").initials, "?");
    eq(logic.agentMark("\ud83d\udce6box").initials, "\ud83d\udce6B");
    const hues = new Set();
    for (let i = 0; i < 200; i++) { const h = logic.agentMark("agent-" + i).hue; assert(Number.isInteger(h) && h >= 0 && h <= 7, "hue range"); hues.add(h); }
    eq(hues.size, 8);
  '
}

@test "a refresh keeps focus and the open thread: gone rows leave first and no surviving row is moved" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const iso = (min) => new Date(Date.parse("2026-12-20T12:00:00Z") + min * 60000).toISOString().replace(/\.\d{3}Z$/, "Z");
    const msg = (n) => ({ state: "unread", id: "inbox/a/m" + n + ".md", file: "m" + n + ".md", inbox: "a", from: "b", to: "a", topic: "t" + n, context: "c",
      sent: iso(n), in_reply_to: "none", needs: "check " + n, hold: null, release: null, status: "verified", key_note: null, body: "body " + n });
    const data = (seq, ns) => ({ format: 1, seq, days: 7, store: { title: "S" }, members: [], holds: [], messages: ns.map(msg) });
    const feed = doc.getElementById("feed-list"), reqs = doc.getElementById("req-list");
    const rowIds = () => feed.children.map(w => w.children[1].getAttribute("data-msg-id").replace(/^inbox\/a\/m|\.md$/g, "")).join(",");
    app.applyStatus({ format: 1, seq: 1, checked_at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: null }, "");

    app.applyData(data(1, [1, 2, 3, 4, 5]));
    assert(rowIds() === "5,4,3,2,1", "newest first: " + rowIds());
    let row3 = feed.children[2].children[1]; const req3 = reqs.children[2];
    row3.focus(); ops.moved = 0;

    // The two newest rows leave (they sit before the focused row) and a new one arrives
    app.applyData(data(2, [1, 2, 3, 6]));
    assert(rowIds() === "6,3,2,1", "after refresh: " + rowIds());
    assert(ops.moved === 0, "a surviving row was moved " + ops.moved + " time(s); moving a row drops its focus");
    assert(doc.activeElement === row3 && feed.children[1].children[1] === row3, "the focused feed row must stay the same focused node");
    assert(reqs.children[1] === req3, "the request button must be the same node");

    // The same with a thread open: it stays open on the same message, and nothing is announced as gone
    app.openThread("inbox/a/m3.md", "inbox/a/m3.md", "feed", true);
    assert(doc.activeElement.id === "thread-close", "focus moves into the thread");
    const card = doc.getElementById("thread-chain-list").children[0]; ops.moved = 0;
    app.applyData(data(3, [2, 3, 6, 7]));
    assert(rowIds() === "7,6,3,2" && ops.moved === 0, "open thread refresh: " + rowIds() + " moved " + ops.moved);
    assert(doc.activeElement.id === "thread-close", "focus stays in the thread across a refresh");
    assert(doc.getElementById("thread-chain-list").children[0] === card && card.attrs["aria-current"] === "true", "the open message keeps its node");
    assert(row3.getAttribute("aria-pressed") === "true" && !doc.getElementById("thread-pane").hidden, "thread still open");
    assert(!doc.getElementById("live-announce").textContent.includes("no longer"), "nothing vanished");
    // The open message is consumed: its body and its open Details are the same nodes, so a selection and focus in them stay
    const main = card.children[1], pre = main.children.find(n => n.tagName === "PRE"), det = main.children.find(n => n.tagName === "DETAILS");
    det.children[0].focus(); const facts0 = det.children[1].children.length;
    const d4 = data(4, [2, 3, 6, 7]); d4.messages.find(m => m.file === "m3.md").state = "consumed";
    app.applyData(d4);
    assert(main.children.includes(pre) && main.children.includes(det) && card.children[1] === main, "body and Details keep their nodes");
    assert(doc.activeElement === det.children[0], "focus stays on Details");
    assert(!main.children[0].children.some(n => n.className === "msg-unread") && det.children[1].children.length === facts0, "the card itself is updated");
    assert(main.children.map(n => n.tagName + "." + n.className.split(" ")[0]).join() === "DIV.msg-head,PRE.msg-body,DIV.flags,DETAILS.msg-details", "order: " + main.children.map(n => n.className));
    doc.getElementById("thread-close").focus();
    app.closeThread();
    assert(doc.activeElement === row3 && row3.getAttribute("aria-pressed") === "false", "closing returns focus to the row that opened it");
    // A minute later, with no new data, the time labels move on by themselves
    const rel = data(5, [2, 6, 7]); rel.messages[2].sent = new Date(Date.now() - 600000).toISOString().replace(/\.\d{3}Z$/, "Z"); app.applyData(rel);
    const shown = () => ops.textWrites.filter(t => / min ago$/.test(t)).pop(), RealDate = ctx.Date, was = shown();
    app.tick(); ctx.Date = class extends RealDate { constructor(...a) { if (a.length) super(...a); else super(RealDate.now() + 120000); } static now() { return RealDate.now() + 120000; } };
    app.tick(); ctx.Date = RealDate;
    assert(was === "10 min ago" && shown() === "12 min ago", "relabelled: " + was + " -> " + shown());
    app.applyData(data(6, [1, 2, 3, 6, 7])); row3 = feed.children[2].children[1]; row3.focus();
    // The focused row itself leaves: focus goes to the row now in its place, in the feed and in the requests
    app.applyData(data(7, [2, 6, 7]));
    assert(doc.activeElement === feed.children[2].children[1], "focus moves to the next feed row");
    reqs.children[1].focus();
    app.applyData(data(8, [2, 7]));
    assert(doc.activeElement === reqs.children[1], "focus moves to the next request");
  '
}

@test "rows quiet the normal and keep the exceptional: verify status, key note, preview, exact time" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const text = (n) => (n.nodeType === 3 ? n.textContent : n.children.length ? n.children.map(text).join("") : n.textContent);
    const find = (n, cls) => (n.children || []).reduce((acc, c) => acc.concat((c.className || "").split(" ").includes(cls) ? [c] : [], find(c, cls)), []);
    const msg = (n, o) => Object.assign({ state: "consumed", id: "inbox/a/m" + n + ".md", file: "m" + n + ".md", inbox: "a", from: "bo", to: "al", topic: "t" + n, context: "general",
      sent: "2026-12-2" + n + "T12:00:00Z", in_reply_to: "none", needs: "none", hold: null, release: null, status: "verified", key_note: null, body: "first line\nsecond line" }, o);
    app.applyStatus({ format: 1, seq: 1, checked_at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: null }, "");
    const all = { format: 1, seq: 1, days: 7, store: { title: "S" }, members: [], holds: [], messages: [
      msg(1, {}), msg(2, { status: "bad", key_note: "signature does not match" }), msg(3, { status: "unsigned" }), msg(4, { status: "changed", state: "unread", needs: "look" }),
      msg(5, { status: "misrouted" }), msg(6, { status: "nokey" }), msg(7, { status: "" }), msg(8, { sent: "not a date", file: "x.md" }) ] };
    app.applyData(all);
    const rows = {}; doc.getElementById("feed-list").children.forEach(w => { rows[w.children[1].getAttribute("data-msg-id").slice(9, 10)] = w; });

    // A verified, consumed message carries no tag at all; its row still says who, what and when
    const plain = rows[1].children[1];
    assert(find(plain, "tag").length === 0 && find(plain, "alert").length === 0 && !plain.className.includes("is-danger"), "verified row must stay quiet");
    assert(text(find(plain, "row-preview")[0]) === "first line second line", "preview");
    const tm = find(plain, "row-time")[0];
    assert(tm.tagName === "TIME" && tm.attrs.datetime === "2026-12-21T12:00:00Z" && tm.title === "2026-12-21T12:00:00Z", "exact UTC stamp in datetime and title");
    assert(/^\d{1,2}:\d{2}( [AP]M)?$/.test(text(tm)), "friendly clock time, got " + text(tm));

    // Every other status is spelled out in words on the row, the danger ones marked on the row too
    for (const [n, word, danger] of [[2, "bad", true], [3, "unsigned", false], [4, "changed", true], [5, "misrouted", true], [6, "nokey", false], [7, "unknown", false]]) {
      const b = rows[n].children[1], tags = find(b, "tag");
      assert(tags.length === 1 && text(tags[0]) === word, "status word for " + word + ": " + tags.map(text));
      assert(tags[0].className.includes(danger ? "tag-danger" : "tag-warn") && b.className.includes("is-danger") === danger, "tone for " + word);
    }
    assert(text(find(rows[2].children[1], "key-note")[0]) === "signature does not match", "key note shown in full");
    assert(text(rows[4].children[1]).includes("Unread. ") && !text(plain).includes("Unread"), "unread is said in words");
    assert(text(find(rows[4].children[1], "flag-need")[0]) === "Needslook", "open request shown on the row");
    assert(text(find(rows[8].children[1], "row-time")[0]) === "not a date", "an unreadable date is shown as written");

    // The same words in Open requests, Holds and Members
    app.applyData({ format: 1, seq: 2, days: 7, store: { title: "S" }, messages: [msg(4, { status: "changed", state: "unread", needs: "look" })],
      holds: ["hold", "release", "conflict", "malformed"].map((kind, i) => ({ kind, item: "x#" + i, version: "v", from: "a", to: "b", sent: "2026-12-24T01:00:00Z", file: "h.md", status: i ? "verified" : "bad", key_note: null })),
      members: [{ name: "al", status: "active" }, { name: "bo", status: "retired" }] });
    const tagsOf = (id) => doc.getElementById(id).children.map(n => find(n, "tag").map(t => text(t) + (t.className.includes("tag-danger") ? "!" : "")).join("+")).join(" ");
    assert(tagsOf("req-list") === "changed!", "requests: " + tagsOf("req-list"));
    assert(tagsOf("hold-list") === "hold+bad! release conflict! malformed!", "holds: " + tagsOf("hold-list"));
    assert(tagsOf("member-list") === " retired", "members: " + tagsOf("member-list"));
    assert(doc.getElementById("tab-side-n").textContent === "4", "one request and three holds; a release is not a hold");
    assert(doc.getElementById("req-days").textContent === "last 7 days", "the requests say which days they cover");
    const note = () => doc.getElementById("hold-note").hidden ? 0 : 1;
    assert(note() === 0, "full history: no note");
    app.applyData({ format: 1, seq: 3, days: 7, store: { title: "S", history: "current" }, messages: [msg(1, { from: "", topic: "", sent: "", body: "", status: "bad" })], holds: [], members: [] });
    assert(text(doc.getElementById("req-list")) === "No open requests in the last 7 days.", "none within the days exported: " + text(doc.getElementById("req-list")));
    assert(note() === 1, "a store without history says what the list leaves out");
    app.openThread("inbox/a/m1.md");
    assert(text(find(doc.getElementById("thread-chain-list").children[0], "msg-body")[0]).includes("header can"), "unreadable header is said"); app.closeThread();
    app.applyData(all);

    // Day headings: one per local day, on the first row of that day only
    const heads = doc.getElementById("feed-list").children.map(w => (w.children[0].hidden ? "" : w.children[0].textContent));
    assert(heads.filter(Boolean).length === new Set(heads.filter(Boolean)).size && heads[0] !== "" && heads[heads.length - 1] === "Undated", "day headings: " + heads.join("|"));

    // In the thread the same message shows the tag and note above its body, and its file under Details
    app.openThread("inbox/a/m2.md");
    const card = doc.getElementById("thread-chain-list").children[0];
    assert(text(find(card, "tag")[0]) === "bad" && text(find(card, "key-note")[0]) === "signature does not match", "thread card status");
    assert(text(find(card, "msg-body")[0]) === "first line\nsecond line", "body keeps its line breaks");
    assert(text(find(card, "msg-facts")[0]).includes("m2.md") && text(find(card, "msg-facts")[0]).includes("Verifybad"), "details carry file and verify result");
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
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

    // 4. After every poll, good or bad, the next one is scheduled
    const pollTimers = () => ops.timers.filter(t => t.fn === app.pollOnce).length;
    const poll = (status) => { app.pollOnce(); const sc = ops.scripts[ops.scripts.length - 1]; if (status) { ctx.__agentMailboxStatus(status); sc.onload(); } else sc.onerror(); return ops.scripts[ops.scripts.length - 1] === sc ? null : ops.scripts[ops.scripts.length - 1]; };
    const st = (o) => Object.assign({ format: 1, seq: 1, checked_at: nowIso, interval: 30, error: null }, o);
    const pill = () => doc.getElementById("freshness-pill").textContent;
    let n = pollTimers();
    assert(poll(st()) === null && pollTimers() === n + 1 && pill().startsWith("Live"), "a good check with nothing new schedules the next: " + pill());

    // 5. status.js goes missing: never "Live" from the old one. Back with a new seq (the folder made again), its data is shown
    n = pollTimers();
    assert(poll(null) === null && pollTimers() === n + 1 && pill() === "status.js unavailable", "failed status load: " + pill());
    const d9 = poll(st({ seq: 9 }));
    assert(d9 && /^data\.js/.test(d9.src), "a new seq loads data.js");
    ctx.__agentMailboxData(goodData(9, 4)); d9.onload();
    assert(doc.getElementById("feed-count").textContent === "4" && pill().startsWith("Live"), "new folder shown");

    // 6. Newer messages still loading: the page keeps the last check that goes with what it shows
    const s6b = st({ seq: 2, checked_at: new Date(Date.parse(nowIso) + 1000).toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 77 });
    const slow = poll(s6b); app.tick();
    assert(slow && pill().includes("every 30 s"), "status.js of messages not shown yet must not count: " + pill());
    slow.onerror();
    const old = poll(s6b); ctx.__agentMailboxData(goodData(1, 4)); old.onload();
    assert(/newer messages than these/.test(doc.getElementById("alert-banner-text").textContent) && !pill().startsWith("Live"), "older data than the status: " + pill());
    const nos = poll(s6b); ctx.__agentMailboxData(Object.assign(goodData(2, 9), { seq: "2" })); nos.onload();
    assert(doc.getElementById("feed-count").textContent === "4" && !pill().startsWith("Live"), "data.js without a valid seq is not taken");
    const old2 = poll(s6b); assert(old2, "asked for again"); old2.onerror();
    assert(/keeping previous view/.test(pill()), "data.js failed: " + pill());
    const back = poll(s6b); ctx.__agentMailboxData(goodData(2, 4)); back.onload();
    assert(pill().includes("every 77 s"), "loaded: " + pill());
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
    // ...and focus that was elsewhere stays there
    app.applyData(data); app.openThread("inbox/a/1.md", "inbox/a/1.md", "feed", false); doc.getElementById("tab-members").focus();
    app.applyData({ format: 1, seq: 3, days: 7, store: data.store, members: [], messages: [], holds: [] });
    assert(doc.activeElement.id === "tab-members", "a message leaving must not take the focus: " + doc.activeElement.id);
    // A focused row leaves as others come: focus goes to the row after it, else the one before, else the view
    const mk = (n, o) => Object.assign({ state: "unread", id: "inbox/a/k" + n + ".md", file: "k" + n + ".md", inbox: "a", from: "b", to: "a", topic: "k", context: "k" + n, sent: "2026-01-01T00:00:" + (10 + n) + "Z", in_reply_to: "none", needs: "do " + n, status: "verified", body: "x" }, o);
    let seq = 10; const show = (...ms) => app.applyData({ format: 1, seq: seq++, days: 7, store: data.store, members: [], messages: ms, holds: [] });
    const on = () => { const x = doc.activeElement; return (x.attrs["data-req-id"] || x.attrs["data-msg-id"] || x.id).replace(/^inbox.a.|.md$/g, ""); };
    const row = (list, n) => doc.getElementById(list).children.map(r => r.tagName === "BUTTON" ? r : r.children[1]).find(b => (b.attrs["data-req-id"] || b.attrs["data-msg-id"]) === "inbox/a/k" + n + ".md");
    for (const list of ["feed-list", "req-list"]) {
      show(mk(1), mk(2), mk(3)); row(list, 2).focus();
      show(mk(1), mk(3), mk(4), mk(5)); assert(on() === "k1", list + ", next: " + on());
      show(mk(3), mk(4), mk(6)); assert(on() === "k3", list + ", last: " + on());
      show(mk(3, { topic: "new" }), mk(7)); assert(on() === "k3", list + ", still there: " + on());
      show(); assert(on() === "feed-pane", list + ", none left: " + on());
    }
    // Back on a narrow screen goes to the request the message was opened from, or the one after it once that is answered
    ctx.window.innerWidth = 390; show(mk(1), mk(2), mk(3)); app.setTab("side"); row("req-list", 2)._listeners.click();
    show(mk(1), mk(2, { state: "consumed" }), mk(3), mk(4)); app.closeThread();
    assert(on() === "k1" && doc.activeElement.attrs["data-req-id"], "Back after the request was answered: " + on());
    app.setTab("side"); row("req-list", 1)._listeners.click(); show(mk(1, { state: "consumed" })); app.closeThread();
    assert(on() === "tab-side", "Back with no request left: " + on());
    // The open message leaves as another comes: both are said
    show(mk(1)); app.openThread("inbox/a/k1.md", "inbox/a/k1.md", "feed", true); show(mk(2));
    assert(/no longer in this export.*1 new message/.test(doc.getElementById("live-announce").textContent), "said: " + doc.getElementById("live-announce").textContent);
    show(mk(2), mk(3), mk(4)); assert(!/no longer/.test(doc.getElementById("live-announce").textContent), "said once");
    const hd = { to: "a", from: "b", item: "r#1", version: "1", kind: "hold", sent: "2026-01-01T00:00:00Z", status: "verified" };
    app.applyData({ format: 1, seq: 99, days: 7, store: data.store, members: [], messages: [], holds: [hd, Object.assign({}, hd, { version: "2" })] });
    assert(doc.getElementById("hold-list").children.length === 2, "two holds on one item both show");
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
    assert(th.chain.length === 2 && th.sameContext.length === 6, "expected 2 chain + 6 context, got " + th.chain.length + "+" + th.sameContext.length);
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

@test "focus stays in thread when context list empties and moves off disappearing Show more" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "Demo", require_signatures: false, history: "full" };
    let seq = 1;
    const mk = (i, ctxName, o) => {
      const ts = new Date(Date.parse("2026-12-01T00:00:00Z") + i * 60000).toISOString().replace(/\.\d{3}Z$/, "Z");
      const file = ts.replace(/[-:]/g, "") + "-al-m-" + i + ".md";
      return Object.assign({
        state: "unread", id: "inbox/bo/" + file, file, inbox: "bo",
        from: "al", to: "bo", topic: "topic-" + i, context: ctxName || "ctx",
        sent: ts, in_reply_to: "none", needs: "none", hold: null, release: null,
        status: "verified", key_note: null, body: "synthetic " + i
      }, o);
    };
    const show = (ms) => app.applyData({ format: 1, seq: seq++, days: 30, store, members: [], messages: ms, holds: [] });
    const summaryOf = (card) => card.children[1].lastChild.children[0];
    const rowId = (btn) => btn.attrs && btn.attrs["data-msg-id"] || btn.id;
    const ctxList = doc.getElementById("thread-ctx-list");
    const chainList = doc.getElementById("thread-chain-list");
    const feedList = doc.getElementById("feed-list");

    // 1a. Focused context card leaves -> neighbor context card, then emptying context stays in open thread on last chain card
    const base = mk(1, "alpha");
    const reply = mk(5, "alpha", { in_reply_to: base.file });
    const c1 = mk(2, "alpha"), c2 = mk(3, "alpha"), c3 = mk(4, "alpha");
    show([base, reply, c1, c2, c3]);
    app.openThread(reply.id, reply.id, "feed", true);
    assert(chainList.children.length === 2, "expected 2 chain cards");
    summaryOf(ctxList.children[1]).focus();
    const keepC1 = summaryOf(ctxList.children[2]);
    show([base, reply, c1, c3]);
    assert(doc.activeElement === keepC1, "middle context card removed -> neighbor context summary, got " + (doc.activeElement.id || doc.activeElement.tagName));
    summaryOf(ctxList.children[0]).focus();
    const keepLastCtx = summaryOf(ctxList.children[1]);
    show([base, reply, c1]);
    assert(doc.activeElement === keepLastCtx, "first context card removed -> remaining context summary");
    summaryOf(ctxList.children[0]).focus();
    show([base, reply]);
    assert(doc.activeElement === summaryOf(chainList.children[1]), "context list emptied (desktop) -> last chain summary, got " + (doc.activeElement.id || doc.activeElement.tagName));
    ctx.window.innerWidth = 390;
    show([base, reply, c1]);
    summaryOf(ctxList.children[0]).focus();
    show([base, reply]);
    assert(doc.activeElement === summaryOf(chainList.children[1]), "context list emptied (mobile) -> last chain summary, got " + (doc.activeElement.id || doc.activeElement.tagName));
    ctx.window.innerWidth = 1440;
    app.closeThread();

    // 1b. Feed "Show more" stays focused while visible, then moves to updated bottom row (or fallback when empty)
    const many = [];
    for (let i = 0; i < 205; i++) many.push(mk(i, "feed-" + i));
    show(many);
    assert(!doc.getElementById("feed-more").hidden, "feed-more should be visible with 205 rows");
    doc.getElementById("feed-more-btn").focus();
    show(many.slice(3)); // 202 messages -> feed-more still visible
    assert(!doc.getElementById("feed-more").hidden && doc.activeElement === doc.getElementById("feed-more-btn"), "feed-more-btn stays focused while still shown");
    show(many.slice(10)); // 195 messages -> feed-more hides, last row is many[10]
    assert(doc.getElementById("feed-more").hidden, "feed-more should hide at 195 rows");
    assert(rowId(doc.activeElement) === many[10].id, "feed-more disappeared -> last surviving feed row (" + many[10].id + "), got " + rowId(doc.activeElement));

    // Old last visible row re-sorted upward while feed shrinks below limit -> focus stays at updated bottom row
    show(many);
    doc.getElementById("feed-more-btn").focus();
    const promoted = Object.assign({}, many[5], { sent: "2026-12-30T00:00:00Z" });
    show(many.slice(10).concat([promoted])); // 196 rows, old last row many[5] is now at top
    assert(doc.getElementById("feed-more").hidden && rowId(doc.activeElement) === many[10].id, "feed-more re-sorted bottom -> updated bottom row (" + many[10].id + "), got " + rowId(doc.activeElement));

    // Disjoint replacement where feed-more hides -> last row in new feed
    show(many);
    doc.getElementById("feed-more-btn").focus();
    const fresh = [mk(500, "x"), mk(501, "x"), mk(502, "x")];
    show(fresh);
    assert(doc.getElementById("feed-more").hidden && rowId(doc.activeElement) === fresh[0].id, "feed-more disjoint replacement -> last row (" + fresh[0].id + "), got " + rowId(doc.activeElement));

    // Feed empties while feed-more-btn focused -> pane (desktop) / tab (mobile)
    show(many);
    doc.getElementById("feed-more-btn").focus();
    show([]);
    assert(doc.activeElement.id === "feed-pane", "feed-more emptied (desktop) -> feed-pane, got " + doc.activeElement.id);
    ctx.window.innerWidth = 390;
    show(many);
    doc.getElementById("feed-more-btn").focus();
    show([]);
    assert(doc.activeElement.id === "tab-feed", "feed-more emptied (mobile) -> tab-feed, got " + doc.activeElement.id);
    ctx.window.innerWidth = 1440;

    // 1b. Context "Show more" stays focused while visible, then moves to last surviving context card, or last chain card when emptied
    const target = mk(1000, "shared");
    const targetReply = mk(1001, "shared", { in_reply_to: target.file });
    const ctxMany = [];
    for (let i = 0; i < 205; i++) ctxMany.push(mk(i, "shared"));
    show([target, targetReply].concat(ctxMany));
    app.openThread(targetReply.id, targetReply.id, "feed", true);
    assert(!doc.getElementById("ctx-more").hidden, "ctx-more should be visible with 205 context rows");
    doc.getElementById("ctx-more-btn").focus();
    show([target, targetReply].concat(ctxMany.slice(3))); // 202 context rows -> still visible
    assert(!doc.getElementById("ctx-more").hidden && doc.activeElement === doc.getElementById("ctx-more-btn"), "ctx-more-btn stays focused while still shown");
    show([target, targetReply].concat(ctxMany.slice(10))); // 195 context rows -> hides
    assert(doc.getElementById("ctx-more").hidden, "ctx-more should hide at 195 rows");
    assert(doc.activeElement === summaryOf(ctxList.children[ctxList.children.length - 1]), "ctx-more disappeared -> last surviving context card summary, got " + (doc.activeElement.id || doc.activeElement.tagName));

    show([target, targetReply].concat(ctxMany));
    doc.getElementById("ctx-more-btn").focus();
    show([target, targetReply]);
    assert(doc.getElementById("ctx-more").hidden && doc.getElementById("thread-ctx-wrap").hidden, "ctx-more and ctx-wrap should hide when 0 context rows remain");
    assert(doc.activeElement === summaryOf(chainList.children[1]), "ctx-more emptied -> last chain card summary, got " + (doc.activeElement.id || doc.activeElement.tagName));
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "hold and message dates without a year gain the year across New Year on tick() and applyData()" {
  TZ=UTC run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "NY", require_signatures: false, history: "full" };
    const textOf = (n) => !n ? "" : n.nodeType === 3 ? n.textContent : (n.children.length ? n.children.map(textOf).join("") : n.textContent);
    const findTag = (n, tag) => {
      if (!n) return null;
      if (n.tagName === tag) return n;
      for (const c of n.children || []) { const r = findTag(c, tag); if (r) return r; }
      return null;
    };
    const origNow = Date.now;
    let fakeNow = Date.parse("2026-12-31T23:59:30Z");
    Date.now = () => fakeNow;
    try {
      const mkData = (seq, sent) => ({
        format: 1, seq, days: 30, store, members: [],
        messages: [{
          state: "unread", id: "inbox/bo/m" + seq + ".md", file: "m1.md", inbox: "bo",
          from: "al", to: "bo", topic: "year-check", context: "ny", sent,
          in_reply_to: "none", needs: "review", hold: null, release: null,
          status: "verified", key_note: null, body: "synthetic"
        }],
        holds: [{ to: "bo", from: "al", item: "rel#1", version: "1", kind: "hold", sent, file: "m1.md", status: "verified", key_note: null }]
      });
      const checkYears = (want, label) => {
        const feedDay = textOf(doc.getElementById("feed-list").children[0].children[0]);
        const cardTime = textOf(findTag(doc.getElementById("thread-chain-list").children[0], "TIME"));
        const reqTime = textOf(findTag(doc.getElementById("req-list").children[0], "TIME"));
        const holdTime = textOf(findTag(doc.getElementById("hold-list").children[0], "TIME"));
        for (const [name, txt] of [["feed day", feedDay], ["thread time", cardTime], ["request time", reqTime], ["hold date", holdTime]]) {
          assert(txt.includes("2026") === want, label + " " + name + " expected 2026=" + want + ", got: " + JSON.stringify(txt));
        }
      };

      // Path 1: tick() across midnight on Dec 31 -> Jan 1
      app.applyStatus({ format: 1, seq: 1, checked_at: new Date(fakeNow).toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: null }, "");
      app.applyData(mkData(1, "2026-12-20T12:00:00Z"));
      app.openThread("inbox/bo/m1.md", "inbox/bo/m1.md", "feed", false);
      app.tick();
      checkYears(false, "before NY (tick)");

      fakeNow = Date.parse("2027-01-01T00:00:30Z");
      app.tick();
      checkYears(true, "after NY (tick)");

      // Path 2: applyData() across midnight without calling tick()
      fakeNow = Date.parse("2026-12-31T23:59:30Z");
      const sameDayMsg = (seq) => ({
        format: 1, seq, days: 30, store, members: [],
        messages: [{
          state: "unread", id: "inbox/bo/m2.md", file: "m2.md", inbox: "bo",
          from: "al", to: "bo", topic: "year-check-2", context: "ny2", sent: "2026-12-19T12:00:00Z",
          in_reply_to: "none", needs: "review", hold: null, release: null,
          status: "verified", key_note: null, body: "synthetic"
        }],
        holds: [{ to: "bo", from: "al", item: "rel#2", version: "1", kind: "hold", sent: "2026-12-19T12:00:00Z", file: "m2.md", status: "verified", key_note: null }]
      });
      app.applyData(sameDayMsg(2));
      app.openThread("inbox/bo/m2.md", "inbox/bo/m2.md", "feed", false);
      checkYears(false, "before NY (applyData)");

      fakeNow = Date.parse("2027-01-01T00:00:30Z");
      app.applyData(sameDayMsg(3));
      checkYears(true, "after NY (applyData)");
    } finally {
      Date.now = origNow;
    }
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "warning band appearing and disappearing in wide shell mode keeps reading place" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    ctx.window.innerWidth = 1440;
    ctx.window.innerHeight = 900;
    ctx.window.matchMedia = () => ({ matches: true });
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "Band", require_signatures: false, history: "full" };
    const msgs = [];
    for (let i = 0; i < 20; i++) {
      const ts = new Date(Date.parse("2026-12-20T00:00:00Z") + i * 60000).toISOString().replace(/\.\d{3}Z$/, "Z");
      msgs.push({ state: "unread", id: "inbox/bo/b" + i + ".md", file: "b" + i + ".md", inbox: "bo", from: "al", to: "bo", topic: "row " + i, context: "c", sent: ts, in_reply_to: "none", needs: "none", status: "verified", body: "x" });
    }
    const banner = doc.getElementById("alert-banner");
    const bannerText = doc.getElementById("alert-banner-text");
    const feedPane = doc.getElementById("feed-pane");
    const feedHead = doc.getElementById("feed-head");
    const threadPane = doc.getElementById("thread-pane");
    const threadHead = doc.getElementById("thread-head");
    const sideCol = doc.getElementById("side-col");
    const feedList = doc.getElementById("feed-list");
    const bandOff = () => banner.hidden ? 0 : bannerText.textContent.length > 90 ? 72.6 : 46.3;
    const rect = (top, h) => ({ top, bottom: top + h, height: h });
    feedPane.getBoundingClientRect = () => rect(60 + bandOff(), 840 - bandOff());
    feedHead.offsetHeight = 40;
    feedHead.getBoundingClientRect = () => rect(60 + bandOff(), 40);
    threadPane.getBoundingClientRect = () => rect(60 + bandOff(), 840 - bandOff());
    threadHead.offsetHeight = 50;
    threadHead.getBoundingClientRect = () => rect(60 + bandOff(), 50);
    sideCol.getBoundingClientRect = () => rect(60 + bandOff(), 840 - bandOff());

    const fresh = { format: 1, seq: 1, checked_at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: null };
    const staleStatus = { format: 1, seq: 1, checked_at: new Date(Date.now() - 600000).toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: null };
    const errStatus = { format: 1, seq: 1, checked_at: new Date(Date.now() - 600000).toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: "fetch failed with a long enough diagnostic message to wrap to two lines" };
    const holds = [];
    for (let i = 0; i < 12; i++) holds.push({ to: "bo", from: "al", item: "pkg-" + i, version: "v1", kind: "hold", sent: "2026-12-20T00:00:00Z", file: "h" + i + ".md", status: "verified", key_note: null });
    app.applyStatus(fresh, "");
    app.applyData({ format: 1, seq: 1, days: 7, store, members: [], messages: msgs, holds });
    app.openThread(msgs[19].id, msgs[19].id, "feed", false);
    const chainList = doc.getElementById("thread-chain-list");
    const holdList = doc.getElementById("hold-list");
    const wireRows = (list, pane, headH, rowH) => {
      list.children.forEach((row) => {
        Object.defineProperty(row, "isConnected", { get() { return list.children.indexOf(row) >= 0; } });
        row.getBoundingClientRect = () => {
          const idx = list.children.indexOf(row);
          return rect(60 + headH + bandOff() + idx * rowH - pane.scrollTop, rowH);
        };
      });
    };
    wireRows(feedList, feedPane, 40, 80);
    wireRows(chainList, threadPane, 50, 120);
    wireRows(doc.getElementById("thread-ctx-list"), threadPane, 50, 120);
    wireRows(holdList, sideCol, 0, 70);

    feedPane.scrollTop = 300;
    threadPane.scrollTop = 260;
    sideCol.scrollTop = 220;
    const row5 = feedList.children[5];
    const card0 = chainList.children[0];
    const hold4 = holdList.children[4];
    const yFeed = row5.getBoundingClientRect().top;
    const yThread = card0.getBoundingClientRect().top;
    const ySide = hold4.getBoundingClientRect().top;
    const checkPanes = (delta, label) => {
      assert(Math.abs(feedPane.scrollTop - (300 + delta)) < 0.01, "feed scrollTop " + label + ": " + feedPane.scrollTop);
      assert(Math.abs(row5.getBoundingClientRect().top - yFeed) < 0.01, "feed row y shifted " + label);
      assert(Math.abs(threadPane.scrollTop - (260 + delta)) < 0.01, "thread scrollTop " + label + ": " + threadPane.scrollTop);
      assert(Math.abs(card0.getBoundingClientRect().top - yThread) < 0.01, "thread card y shifted " + label);
      assert(Math.abs(sideCol.scrollTop - (220 + delta)) < 0.01, "side scrollTop " + label + ": " + sideCol.scrollTop);
      assert(Math.abs(hold4.getBoundingClientRect().top - ySide) < 0.01, "side hold y shifted " + label);
    };

    app.applyStatus(staleStatus, "");
    assert(!banner.hidden && banner.getAttribute("data-tone") === "warn", "stale warning band should appear");
    checkPanes(46.3, "on stale band appear");

    // Banner stays visible but grows taller (46.3 -> 72.6) and changes tone (warn -> err)
    app.applyStatus(errStatus, "");
    assert(!banner.hidden && banner.getAttribute("data-tone") === "err", "error band should replace stale band");
    checkPanes(72.6, "on band growth");

    // Re-entrant applyData() shows and clears the "newer messages" banner while preserving all columns
    app.applyStatus(fresh, "");
    assert(banner.hidden, "band should hide");
    checkPanes(0, "on band hide");
    app.applyData({ format: 1, seq: 0, days: 7, store, members: [], messages: msgs, holds });
    assert(!banner.hidden, "applyData() info band should appear");
    checkPanes(46.3, "on applyData() info band appear");
    app.applyData({ format: 1, seq: 1, days: 7, store, members: [], messages: msgs, holds });
    assert(banner.hidden, "applyData() info band should clear");
    checkPanes(0, "on applyData() info band clear");

    feedPane.scrollTop = 0; threadPane.scrollTop = 0; sideCol.scrollTop = 0;
    app.applyStatus(staleStatus, "");
    assert(!banner.hidden && feedPane.scrollTop === 0 && threadPane.scrollTop === 0 && sideCol.scrollTop === 0, "at scrollTop=0, band appear must not shift any column");
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "hold changing in place reuses DOM node and shows updated version, kind, status, and key_note" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "Holds", require_signatures: false, history: "full" };
    const textOf = (n) => !n ? "" : n.nodeType === 3 ? n.textContent : (n.children.length ? n.children.map(textOf).join(" ") : n.textContent);
    const holdList = doc.getElementById("hold-list");

    app.applyData({
      format: 1, seq: 1, days: 7, store, members: [], messages: [],
      holds: [{ to: "a", from: "b", item: "r#1", version: "v1", kind: "hold", sent: "2026-12-20T12:00:00Z", status: "verified", key_note: null }]
    });
    assert(holdList.children.length === 1, "expected 1 hold");
    assert(doc.getElementById("tab-side-n").textContent === "1", "expected active hold badge 1");
    const nodeBefore = holdList.children[0];
    assert(nodeBefore.children[0].children[1].className === "tag tag-hold" && nodeBefore.children[0].children[1].textContent === "hold", "initial hold tag mismatch");

    app.applyData({
      format: 1, seq: 2, days: 7, store, members: [], messages: [],
      holds: [{ to: "a", from: "b", item: "r#1", version: "v2", kind: "release", sent: "2026-12-20T12:00:00Z", status: "changed", key_note: "key rotated" }]
    });
    assert(holdList.children.length === 1 && holdList.children[0] === nodeBefore, "expected hold DOM node to be reused in place");
    assert(doc.getElementById("tab-side-n").textContent === "0", "release should decrement tab-side-n to 0");
    assert(nodeBefore.children[0].children[1].className === "tag" && nodeBefore.children[0].children[1].textContent === "release", "updated tag should be release");
    assert(nodeBefore.children[2] && nodeBefore.children[2].className.includes("is-danger"), "expected danger alert node");
    const after = textOf(nodeBefore);
    for (const want of ["v2", "release", "changed", "key rotated"]) assert(after.includes(want), "updated hold missing " + want + ": " + after);
    assert(!after.includes("v1") && !after.includes("hold"), "updated hold still shows stale v1/hold: " + after);

    app.applyData({
      format: 1, seq: 3, days: 7, store, members: [], messages: [],
      holds: [{ to: "a", from: "b", item: "r#1", version: "v2", kind: "release", sent: "2026-12-20T12:00:00Z", status: "verified", key_note: null }]
    });
    assert(holdList.children[0] === nodeBefore && nodeBefore.children.length === 2, "reverting to verified/null should clear alert node in place");
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "focus move onto a card taller than the view keeps the focused control on screen with minimal scroll" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    ctx.window.innerWidth = 1440;
    ctx.window.innerHeight = 900;
    ctx.window.matchMedia = () => ({ matches: true });
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "Tall", require_signatures: false, history: "full" };
    const feedPane = doc.getElementById("feed-pane");
    const feedHead = doc.getElementById("feed-head");
    const sideCol = doc.getElementById("side-col");
    const threadPane = doc.getElementById("thread-pane");
    const threadHead = doc.getElementById("thread-head");
    const chainList = doc.getElementById("thread-chain-list");
    const ctxList = doc.getElementById("thread-ctx-list");
    const rect = (top, h) => ({ top, bottom: top + h, height: h });
    const summaryOf = (card) => card.children[1].lastChild.children[0];
    let seq = 1;
    const mk = (i, o) => {
      const ts = new Date(Date.parse("2026-12-20T00:00:00Z") + i * 60000).toISOString().replace(/\.\d{3}Z$/, "Z");
      const file = ts.replace(/[-:]/g, "") + "-al-t-" + i + ".md";
      return Object.assign({ state: "unread", id: "inbox/bo/" + file, file, inbox: "bo", from: "al", to: "bo", topic: "T" + i, context: "alpha", sent: ts, in_reply_to: "none", needs: "none", status: "verified", body: "line\n".repeat(30) }, o);
    };
    const show = (ms) => app.applyData({ format: 1, seq: seq++, days: 30, store, members: [], messages: ms, holds: [] });

    // v.top = 128, v.bottom = 900 (view height = 772)
    feedPane.getBoundingClientRect = () => rect(60, 840);
    feedHead.offsetHeight = 40;
    feedHead.getBoundingClientRect = () => rect(60, 40);
    sideCol.getBoundingClientRect = () => rect(60, 840);
    threadPane.getBoundingClientRect = () => rect(60, 840);
    threadHead.offsetHeight = 68;
    threadHead.getBoundingClientRect = () => rect(60, 68);
    const wireCards = (heights) => {
      let y = 140;
      const all = [];
      for (const c of chainList.children) all.push({ c, h: heights.get(c) || 160 });
      for (const c of ctxList.children) all.push({ c, h: heights.get(c) || 160 });
      for (const entry of all) {
        const start = y;
        y += entry.h;
        if (!entry.c._connWired) {
          entry.c._connWired = true;
          Object.defineProperty(entry.c, "isConnected", { get() { return chainList.children.includes(entry.c) || ctxList.children.includes(entry.c); } });
        }
        entry.c.getBoundingClientRect = () => rect(start - threadPane.scrollTop, entry.h);
        summaryOf(entry.c).getBoundingClientRect = () => rect(start + entry.h - 30 - threadPane.scrollTop, 26);
      }
    };

    // Case 1: 30-line (950px) chain card when lower context card leaves while scrolled to clamped bottom (190)
    const base = mk(1);
    const c1 = mk(2, { body: "short" });
    show([base, c1]);
    app.openThread(base.id, base.id, "feed", true);
    const heights = new Map([[chainList.children[0], 950], [ctxList.children[0], 120]]);
    wireCards(heights);
    threadPane.scrollTop = 190; // after lower card vanishes, Details sits at y = 870..896 inside [128, 900]
    ctxList.children[0].getBoundingClientRect = () => rect(770, 120);
    summaryOf(ctxList.children[0]).getBoundingClientRect = () => rect(860, 26);
    summaryOf(ctxList.children[0]).focus();
    show([base]);
    wireCards(heights);
    assert(doc.activeElement === summaryOf(chainList.children[0]), "case 1: focus should land on chain card Details");
    assert(threadPane.scrollTop === 190, "case 1: scrollTop must stay at 190 (not jump to card top), got " + threadPane.scrollTop);
    const r1 = summaryOf(chainList.children[0]).getBoundingClientRect();
    assert(r1.top >= 128 && r1.bottom <= 900, "case 1: Details off screen: " + r1.top + ".." + r1.bottom);

    // Case 2: tall chain card where Details starts below v.bottom (scrolls down only enough so bottom === 900)
    show([base, c1]);
    heights.set(chainList.children[0], 950); heights.set(ctxList.children[0], 120);
    wireCards(heights);
    threadPane.scrollTop = 100; // card bottom 990, Details 960..986 (below 900); make ctx card and summary visible so held=true
    const ctxCard = ctxList.children[0];
    ctxCard.getBoundingClientRect = () => rect(770, 120);
    summaryOf(ctxCard).getBoundingClientRect = () => rect(860, 26);
    summaryOf(ctxCard).focus();
    show([base]);
    wireCards(heights);
    assert(threadPane.scrollTop === 186, "case 2: should scroll down just 86px to 186, got " + threadPane.scrollTop);

    // Case 3: tall card where Details starts above v.top (scrolls up only enough so top === 128)
    const c2 = mk(3, { body: "short" });
    show([base, c1, c2]);
    heights.set(chainList.children[0], 160);
    heights.set(ctxList.children[0], 950);
    heights.set(ctxList.children[1], 120);
    wireCards(heights);
    threadPane.scrollTop = 1180; // ctx0 Details at 140 + 160 + 950 - 30 - 1180 = 40..66 (above 128)
    ctxList.children[1].getBoundingClientRect = () => rect(770, 120);
    summaryOf(ctxList.children[1]).getBoundingClientRect = () => rect(860, 26);
    summaryOf(ctxList.children[1]).focus();
    show([base, c2]); // lower card c1 (children[1]) leaves -> focus moves up to tall c2 (children[0]) Details at 40..66
    assert(doc.activeElement === summaryOf(ctxList.children[0]), "case 3: focus should land on tall context card Details");
    assert(threadPane.scrollTop === 1092, "case 3: should scroll up just 88px to 1092, got " + threadPane.scrollTop);

    // Case 4: short card still scrolls the whole card into view
    show([base, c1, c2]);
    heights.set(chainList.children[0], 160);
    heights.set(ctxList.children[0], 180);
    heights.set(ctxList.children[1], 120);
    wireCards(heights);
    threadPane.scrollTop = 240; // ctx0 is at 60..240 (partially above v.top = 128)
    summaryOf(ctxList.children[1]).focus();
    show([base, c2]); // lower card c1 (children[1]) leaves -> focus moves up to short c2 (children[0]) at 60..240
    assert(threadPane.scrollTop === 172, "case 4: short card should scroll whole card top to 128 (scrollTop 172), got " + threadPane.scrollTop);
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "inRefresh guard preserves restoreFocus when open message disappears alongside a warning band change" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    ctx.window.innerWidth = 1440;
    ctx.window.innerHeight = 900;
    ctx.window.matchMedia = () => ({ matches: true });
    const rect = (top, h) => ({ top, bottom: top + h, height: h });
    for (const id of ["feed-pane", "feed-head", "thread-pane", "thread-head", "side-col"]) {
      doc.getElementById(id).getBoundingClientRect = () => rect(60, 840);
    }
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "Guard", require_signatures: false, history: "full" };
    const threadPane = doc.getElementById("thread-pane");
    const chainList = doc.getElementById("thread-chain-list");
    const threadClose = doc.getElementById("thread-close");
    chainList.parentNode = threadPane;
    threadClose.parentNode = threadPane;
    Object.defineProperty(threadPane, "hidden", {
      get() { return this._h || false; },
      set(v) { this._h = Boolean(v); if (this._h && this.contains(doc.activeElement)) doc.activeElement = doc.body; }
    });
    const m1 = { state: "unread", id: "inbox/bo/g1.md", file: "g1.md", inbox: "bo", from: "al", to: "bo", topic: "G1", context: "g", sent: "2026-12-20T00:01:00Z", in_reply_to: "none", needs: "none", status: "verified", body: "one" };
    const m2 = { state: "unread", id: "inbox/bo/g2.md", file: "g2.md", inbox: "bo", from: "al", to: "bo", topic: "G2", context: "g", sent: "2026-12-20T00:02:00Z", in_reply_to: "none", needs: "none", status: "verified", body: "two" };

    app.applyStatus({ format: 1, seq: 1, checked_at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: null }, "");
    app.applyData({ format: 1, seq: 1, days: 7, store, members: [], messages: [m1, m2], holds: [] });
    app.openThread(m2.id, m2.id, "feed", true);
    assert(doc.activeElement === threadClose && threadPane.contains(doc.activeElement), "precondition: focus must be on #thread-close inside thread-pane");

    // seq=0 < status.seq=1 triggers the banner inside applyData() while m2 vanishes
    app.applyData({ format: 1, seq: 0, days: 7, store, members: [], messages: [m1], holds: [] });
    assert(!doc.getElementById("alert-banner").hidden, "banner should appear on seq < status.seq");
    assert(doc.activeElement !== doc.body, "focus must not drop to document.body when inRefresh guards applyData()");
    assert(doc.activeElement.getAttribute("data-msg-id") === m1.id, "expected restoreFocus to land on surviving feed row m1, got " + (doc.activeElement.id || doc.activeElement.tagName));
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "short, wide window uses sticky offset plus heading height even when heading box is negative" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    ctx.window.innerWidth = 1000;
    ctx.window.innerHeight = 440;
    ctx.window.matchMedia = () => ({ matches: false });
    const sc = { scrollTop: 0 };
    doc.scrollingElement = sc;
    const rect = (top, h) => ({ top, bottom: top + h, height: h });
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "ShortWide", require_signatures: false, history: "full" };
    const banner = doc.getElementById("alert-banner");
    const feedPane = doc.getElementById("feed-pane");
    const feedHead = doc.getElementById("feed-head");
    const threadPane = doc.getElementById("thread-pane");
    const threadHead = doc.getElementById("thread-head");
    const feedList = doc.getElementById("feed-list");
    const chainList = doc.getElementById("thread-chain-list");
    const ctxList = doc.getElementById("thread-ctx-list");
    const summaryOf = (card) => card.children[1].lastChild.children[0];
    let seq = 1;
    const mk = (i, ctxName, o) => {
      const ts = new Date(Date.parse("2026-12-20T00:00:00Z") + i * 60000).toISOString().replace(/\.\d{3}Z$/, "Z");
      const file = ts.replace(/[-:]/g, "") + "-al-sw-" + i + ".md";
      return Object.assign({ state: "unread", id: "inbox/bo/" + file, file, inbox: "bo", from: "al", to: "bo", topic: "SW " + i, context: ctxName, sent: ts, in_reply_to: "none", needs: "none", status: "verified", body: "synthetic" }, o);
    };
    const show = (ms) => app.applyData({ format: 1, seq: seq++, days: 30, store, members: [], messages: ms, holds: [] });
    const fresh = { format: 1, seq: 1, checked_at: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: null };
    const staleStatus = { format: 1, seq: 1, checked_at: new Date(Date.now() - 600000).toISOString().replace(/\.\d{3}Z$/, "Z"), interval: 30, error: null };

    feedPane.getBoundingClientRect = () => rect(-4500, 5000);
    feedHead.offsetHeight = 48;
    feedHead.getBoundingClientRect = () => rect(-4500, 48);
    threadPane.getBoundingClientRect = () => rect(-1050, 1400);
    threadHead.offsetHeight = 68;
    threadHead.getBoundingClientRect = () => rect(-1050, 68);
    banner.offsetHeight = 46;

    // Case A: open message sits above viewport (y = -960) while heading box is negative (-1050)
    app.applyStatus(fresh, "");
    const base = mk(1, "alpha"), rel = mk(2, "alpha");
    show([base, rel]);
    app.openThread(base.id, base.id, "feed", false);
    const wireChain = () => {
      const c = chainList.children[0];
      if (!c._cw) { c._cw = true; Object.defineProperty(c, "isConnected", { get() { return chainList.children.includes(c); } }); }
      c.getBoundingClientRect = () => rect(140 - sc.scrollTop, 200);
      summaryOf(c).getBoundingClientRect = () => rect(300 - sc.scrollTop, 26);
    };
    const wireCtx = () => {
      const c = ctxList.children[0];
      if (!c._cw) { c._cw = true; Object.defineProperty(c, "isConnected", { get() { return ctxList.children.includes(c); } }); }
      c.getBoundingClientRect = () => rect(200, 120);
      summaryOf(c).getBoundingClientRect = () => rect(280, 26);
    };
    wireChain(); wireCtx();
    sc.scrollTop = 1100;
    summaryOf(ctxList.children[0]).focus();
    show([base]);
    assert(doc.activeElement === summaryOf(chainList.children[0]), "case A: focus should move to open message Details");
    assert(sc.scrollTop === 72, "case A: should scroll up to 72 (base.top = 68), got " + sc.scrollTop);
    assert(chainList.children[0].getBoundingClientRect().top === 68, "case A: base card should land right below 68px heading");

    // Case A2: with a sticky warning band (state.stickyH = 46), top becomes 46 + 68 = 114
    show([base, rel]);
    wireChain(); wireCtx();
    app.applyStatus(staleStatus, "");
    sc.scrollTop = 1100;
    summaryOf(ctxList.children[0]).focus();
    show([base]);
    assert(sc.scrollTop === 26, "case A2: with 46px sticky band should scroll up to 26 (base.top = 114), got " + sc.scrollTop);
    assert(chainList.children[0].getBoundingClientRect().top === 114, "case A2: base card should land at 114 below band + heading");

    // Case B: feed "Show more" disappears while feed heading box is negative (-4500)
    app.applyStatus(fresh, "");
    app.closeThread();
    doc.getElementById("tab-members").focus();
    sc.scrollTop = 0;
    const many = [];
    for (let i = 0; i < 206; i++) many.push(mk(i, "f" + i));
    show(many);
    const wireFeed = () => {
      feedList.children.forEach((row) => {
        if (!row._fw) { row._fw = true; Object.defineProperty(row, "isConnected", { get() { return feedList.children.includes(row); } }); }
        row.getBoundingClientRect = () => rect(77 - sc.scrollTop, 80);
      });
    };
    wireFeed();
    doc.getElementById("feed-more-btn").getBoundingClientRect = () => rect(320, 32);
    doc.getElementById("feed-more-btn").focus();
    sc.scrollTop = 4500;
    show(many.slice(60)); // 146 rows, feed-more hides
    const lastRow = feedList.children[feedList.children.length - 1];
    assert(doc.activeElement === lastRow.children[1], "case B: focus should move to new last feed row");
    assert(sc.scrollTop === 29, "case B: should scroll up to 29 (row.top = 48), got " + sc.scrollTop);
    assert(lastRow.getBoundingClientRect().top === 48, "case B: last row should land right below 48px heading");
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "off-screen focused row leaving moves focus without scrolling the view" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    ctx.window.innerWidth = 1440;
    ctx.window.innerHeight = 900;
    ctx.window.matchMedia = () => ({ matches: true });
    const rect = (top, h) => ({ top, bottom: top + h, height: h });
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "OffScreen", require_signatures: false, history: "full" };
    const feedPane = doc.getElementById("feed-pane");
    const feedHead = doc.getElementById("feed-head");
    const feedList = doc.getElementById("feed-list");
    feedPane.getBoundingClientRect = () => rect(60, 840);
    feedHead.offsetHeight = 40;
    feedHead.getBoundingClientRect = () => rect(60, 40);
    doc.getElementById("side-col").getBoundingClientRect = () => rect(60, 840);
    doc.getElementById("thread-pane").getBoundingClientRect = () => rect(60, 840);
    doc.getElementById("thread-head").offsetHeight = 68;

    const msgs = [];
    for (let i = 0; i < 20; i++) {
      const ts = new Date(Date.parse("2026-12-20T00:00:00Z") + i * 60000).toISOString().replace(/\.\d{3}Z$/, "Z");
      const file = ts.replace(/[-:]/g, "") + "-al-os-" + i + ".md";
      msgs.push({ state: "unread", id: "inbox/bo/" + file, file, inbox: "bo", from: "al", to: "bo", topic: "OS " + i, context: "c" + i, sent: ts, in_reply_to: "none", needs: "none", status: "verified", body: "x" });
    }
    app.applyData({ format: 1, seq: 1, days: 30, store, members: [], messages: msgs, holds: [] });
    feedList.children.forEach((row) => {
      Object.defineProperty(row, "isConnected", { get() { return feedList.children.includes(row); } });
      row.getBoundingClientRect = () => rect(100 + feedList.children.indexOf(row) * 80 - feedPane.scrollTop, 80);
    });

    feedPane.scrollTop = 100; // viewport shows rows ~0..10; row 18 sits off screen at 1440..1520
    const row18 = feedList.children[18];
    const row19Btn = feedList.children[19].children[1];
    assert(row18.getBoundingClientRect().top > 900, "precondition: row 18 must start off screen below");
    row18.children[1].focus();
    const dropId = row18.children[1].getAttribute("data-msg-id");
    app.applyData({ format: 1, seq: 2, days: 30, store, members: [], messages: msgs.filter(m => m.id !== dropId), holds: [] });
    assert(doc.activeElement === row19Btn, "focus should move to surviving neighbor row 19");
    assert(feedPane.scrollTop === 100, "off-screen focused row leaving must not scroll the view, got " + feedPane.scrollTop);
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "focus leaving onto a tall card follows the three-row visibility rule" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    ctx.window.innerWidth = 1440;
    ctx.window.innerHeight = 900;
    ctx.window.matchMedia = () => ({ matches: true });
    const rect = (top, h) => ({ top, bottom: top + h, height: h });
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "Rule3", require_signatures: false, history: "full" };
    const feedPane = doc.getElementById("feed-pane");
    const feedHead = doc.getElementById("feed-head");
    const sideCol = doc.getElementById("side-col");
    const threadPane = doc.getElementById("thread-pane");
    const threadHead = doc.getElementById("thread-head");
    const chainList = doc.getElementById("thread-chain-list");
    const ctxList = doc.getElementById("thread-ctx-list");
    const summaryOf = (card) => card.children[1].lastChild.children[0];
    feedPane.getBoundingClientRect = () => rect(60, 840);
    feedHead.offsetHeight = 40; feedHead.getBoundingClientRect = () => rect(60, 40);
    sideCol.getBoundingClientRect = () => rect(60, 840);
    threadPane.getBoundingClientRect = () => rect(60, 840);
    threadHead.offsetHeight = 68; threadHead.getBoundingClientRect = () => rect(60, 68);
    let seq = 1;
    const mk = (i) => {
      const ts = new Date(Date.parse("2026-12-20T00:00:00Z") + i * 60000).toISOString().replace(/\.\d{3}Z$/, "Z");
      const file = ts.replace(/[-:]/g, "") + "-al-r-" + i + ".md";
      return { state: "unread", id: "inbox/bo/" + file, file, inbox: "bo", from: "al", to: "bo", topic: "R" + i, context: "alpha", sent: ts, in_reply_to: "none", needs: "none", status: "verified", body: "line\n".repeat(150) };
    };
    const show = (ms) => app.applyData({ format: 1, seq: seq++, days: 30, store, members: [], messages: ms, holds: [] });
    const base = mk(1), cNew = mk(2), cOld = mk(3); // newest-first ctxList: [cOld (0), cNew (1)]
    const setup = (scrollTop) => {
      threadPane.scrollTop = 0;
      show([base, cNew, cOld]);
      app.openThread(base.id, base.id, "feed", false);
      const cards = [
        { c: chainList.children[0], start: 140, h: 160 },
        { c: ctxList.children[0], start: 300, h: 2000 },
        { c: ctxList.children[1], start: 2300, h: 1200 }
      ];
      for (const x of cards) {
        if (!x.c._cw) { x.c._cw = true; Object.defineProperty(x.c, "isConnected", { get() { return chainList.children.includes(x.c) || ctxList.children.includes(x.c); } }); }
        x.c.getBoundingClientRect = () => rect(x.start - threadPane.scrollTop, x.h);
        summaryOf(x.c).getBoundingClientRect = () => rect(x.start + x.h - 30 - threadPane.scrollTop, 26);
      }
      threadPane.scrollTop = scrollTop;
      summaryOf(ctxList.children[1]).focus();
    };
    const dropLower = () => show([base, cOld]); // drops cNew (children[1]), leaving tall cOld (children[0])

    // Row 1: focused control on screen -> new control on screen with minimal move (Details at 2270..2296 -> top 128 -> scrollTop 2142)
    setup(2600);
    assert(summaryOf(ctxList.children[1]).getBoundingClientRect().bottom <= 900, "row 1 precondition: control on screen");
    dropLower();
    assert(doc.activeElement === summaryOf(ctxList.children[0]), "row 1: focus on surviving tall card Details");
    assert(threadPane.scrollTop === 2142, "row 1: should scroll minimally to Details (2142), got " + threadPane.scrollTop);

    // Row 2: part of card on screen, focused control off screen below -> next tall card shows from its start (top 128 -> scrollTop 172)
    setup(2000);
    const lc = ctxList.children[1].getBoundingClientRect(), ls = summaryOf(ctxList.children[1]).getBoundingClientRect();
    assert(lc.top < 900 && lc.bottom > 128 && ls.top >= 900, "row 2 precondition: card visible, control off screen");
    dropLower();
    assert(doc.activeElement === summaryOf(ctxList.children[0]), "row 2: focus on surviving tall card Details");
    assert(threadPane.scrollTop === 172, "row 2: should show tall next card from its start (172), got " + threadPane.scrollTop);

    // Row 3: neither card nor control on screen -> view does not move
    setup(300);
    assert(ctxList.children[1].getBoundingClientRect().top >= 900, "row 3 precondition: leaving card off screen");
    dropLower();
    assert(doc.activeElement === summaryOf(ctxList.children[0]), "row 3: focus on surviving tall card Details");
    assert(threadPane.scrollTop === 300, "row 3: view must not move (300), got " + threadPane.scrollTop);
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}

@test "open page redraws a feed row when a message's status changes with null key_note" {
  run_web_js '
    const assert = (c, msg) => { if (!c) throw new Error(msg); };
    const textOf = (n) => !n ? "" : (n.nodeType === 3 ? n.textContent : (n.children && n.children.length ? n.children.map(textOf).join(" ") : (n.textContent || "")));
    const store = { address: "https://example.invalid/s.git", adapter: "git", root: "mailbox", branch: "main", title: "StatusRedraw", require_signatures: true, history: "full" };
    const base = { state: "unread", id: "inbox/bo/20261220T000000Z-al-check.md", file: "20261220T000000Z-al-check.md", inbox: "bo", from: "al", to: "bo", topic: "check", context: "ops", sent: "2026-12-20T00:00:00Z", in_reply_to: "none", needs: "none", hold: null, release: null, key_note: null, body: "hello" };
    app.applyData({ format: 1, seq: 1, days: 7, store, members: [], messages: [Object.assign({}, base, { status: "verified" })], holds: [] });
    const list = doc.getElementById("feed-list");
    assert(list.children.length === 1, "expected 1 feed row");
    assert(!/\bbad\b/.test(textOf(list.children[0])), "verified row should not show bad: " + textOf(list.children[0]));
    app.applyData({ format: 1, seq: 2, days: 7, store, members: [], messages: [Object.assign({}, base, { status: "bad" })], holds: [] });
    assert(list.children.length === 1, "expected 1 feed row after status update");
    const after = textOf(list.children[0]);
    assert(/\bbad\b/.test(after), "row did not redraw with bad status: " + after);
    assert(ops.forbidden.length === 0, "forbidden DOM ops: " + ops.forbidden.join(", "));
  '
}
