/* Bison hub: the code the Job Tracker, BuildTrack and the Lot Pipeline share.
   One copy, kept in the Job Tracker repo and served from
   https://bisondevelopments-bt.github.io/bison-job-tracker/bison-hub.js; each app loads it before its own adapter
   (jt-adapter.js, bt-hub.js, lg-adapter.js). Fix things here once instead of in three places.

   BisonHub.connect(cfg)          the Supabase client for the hub (cfg = { url, anon })
   BisonHub.signIn(sb, options)   sign-in, "choose a password" (invite and reset links), not-allowed screens
   BisonHub.callFn(sb, name, body) call a hub server function; errors come back with .code and .message
   BisonHub.sample(sb, limits)    Claude through the hub's jt-ai function (same calls as the Claude artifact runtime)
   BisonHub.downloads             an ordinary browser download
   BisonHub.lsGet / lsSet / err   small helpers */
(function () {
  "use strict";
  if (window.BisonHub) return;

  // Invite and password-reset links land with #...type=invite|recovery. Note it before the Supabase client reads the link.
  const LINK_TYPE = ((location.hash || "").match(/type=(invite|recovery|signup|magiclink)/) || [])[1] || "";

  const lsGet = (k) => { try { return localStorage.getItem(k); } catch (_) { return null; } };
  const lsSet = (k, v) => { try { localStorage.setItem(k, v); } catch (_) {} };
  const err = (code, message) => Object.assign(new Error(message || code), { code, message: message || code });
  const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
  const whenBody = (f) => (document.body ? f() : document.addEventListener("DOMContentLoaded", f, { once: true }));

  function connect(cfg) {
    return window.supabase.createClient(cfg.url, cfg.anon, { auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true } });
  }

  /* ---------- server functions ---------- */
  async function callFn(sb, name, body) {
    const { data, error } = await sb.functions.invoke(name, { body });
    if (error) {
      let info = {};
      try { info = await error.context.json(); } catch (_) {}
      throw err(info.code || "unavailable", info.message || info.error || error.message);
    }
    return data;
  }

  /* ---------- Claude (sample), through the hub's jt-ai function ---------- */
  const b64 = (blob) => new Promise((res, rej) => { const r = new FileReader(); r.onload = () => res(String(r.result).split(",")[1] || ""); r.onerror = () => rej(r.error); r.readAsDataURL(blob); });
  function parseJSON(t) {
    const s = String(t || "").replace(/^```(?:json)?\s*|\s*```$/g, "").trim();
    try { return JSON.parse(s); } catch (_) {}
    const m = s.match(/[\[{][\s\S]*[\]}]/);
    if (m) { try { return JSON.parse(m[0]); } catch (_) {} }
    throw err("invalid_json", "The answer wasn't valid JSON");
  }
  async function ai(sb, input, opts, wantJson) {
    opts = opts || {};
    const sig = opts.signal;
    const stop = () => { if (sig && sig.aborted) throw err("cancelled", "Stopped"); };
    let msgs = typeof input === "string" ? [{ role: "user", content: input }] : input.map((m) => ({ role: m.role, content: String(m.content) }));
    if (opts.images) {
      const list = opts.images instanceof Blob ? [opts.images] : Array.from(opts.images);
      const imgs = await Promise.all(list.slice(0, 5).map(async (b) => ({ media_type: b.type || "image/jpeg", data: await b64(b) })));
      for (let i = msgs.length - 1; i >= 0; i--) if (msgs[i].role === "user") { msgs[i].images = imgs; break; }
    }
    const tools = (opts.tools || []).map((t) => ({ name: t.name, description: t.description || "", input_schema: t.inputSchema || { type: "object", properties: {} } }));
    let text = "", truncated = false;
    for (let round = 0; round < 8; round++) {
      stop();
      const r = await callFn(sb, "jt-ai", { messages: msgs, tools, tier: opts.modelTier || "default", json: !!wantJson });
      stop();
      text = r.text || "";
      truncated = r.stop === "truncated";
      if (!r.tool_calls || !r.tool_calls.length) break;
      msgs = msgs.concat([{ role: "assistant", content: text, tool_calls: r.tool_calls }]);
      for (const c of r.tool_calls) {
        const t = (opts.tools || []).find((x) => x.name === c.name);
        let out;
        try { out = t ? await t.execute(c.input || {}, { signal: sig }) : { error: "No such tool" }; }
        catch (e) { out = { error: String((e && e.message) || e) }; }
        msgs.push({ role: "tool", tool_call_id: c.id, content: typeof out === "string" ? out : JSON.stringify(out === undefined ? null : out) });
      }
    }
    if (opts.onText && text) opts.onText({ text, delta: text });
    return { text, truncated, modelTierApplied: opts.modelTier || "default" };
  }
  const LIMITS = { maxInputBytes: 65536, images: { maxCount: 5, maxBytes: 5 * 1024 * 1024, mediaTypes: ["image/png", "image/jpeg", "image/gif", "image/webp"] }, tools: true };
  function sample(sb, limits) {
    return Object.assign((input, opts) => ai(sb, input, opts, !!(opts && opts.json)), {
      json: async (input, opts) => parseJSON((await ai(sb, input, opts, true)).text),
      limits: async () => limits || LIMITS,
    });
  }

  /* ---------- downloads ---------- */
  const downloads = Object.freeze({
    async save({ filename, data, mimeType }) {
      const type = mimeType || (String(filename || "").endsWith(".csv") ? "text/csv" : "application/octet-stream");
      const blob = data instanceof Blob ? data : new Blob([data], { type });
      const a = document.createElement("a");
      a.href = URL.createObjectURL(blob); a.download = filename || "download";
      document.body.appendChild(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(a.href), 4000);
      return { saved: true, status: "saved" };
    },
  });

  /* ---------- sign-in ---------- */
  // options: key ("jt" | "bt" | "lg": the screen's element id is <key>-login), app ("Job Tracker"), mark ("J"),
  //          note (line under the name on the sign-in screen), onSignedIn(session, fresh) (fresh = just typed a password)
  // returns { boot(), login(msg, ok), message(text), close() }
  const EMAIL = "bison_last_email";
  const lastEmail = () => lsGet(EMAIL) || lsGet("jt_last_email") || lsGet("lg_last_email") || "";
  function signIn(sb, o) {
    const id = (o.key || "hub") + "-login", S = "#" + id;
    const STYLE = `<style>
${S}{position:fixed;inset:0;z-index:9999;display:grid;place-items:center;background:#1D2733;font:16px/1.45 "Barlow",system-ui,-apple-system,sans-serif;padding:16px;overflow:auto}
${S} form{background:#fff;color:#1D2733;border-radius:12px;padding:28px 24px;width:min(380px,100%);display:grid;gap:14px;box-shadow:0 20px 50px rgba(0,0,0,.35)}
${S} .b{display:flex;align-items:center;gap:10px;font:700 24px "Barlow Semi Condensed","Barlow",system-ui,sans-serif}
${S} .m{width:32px;height:32px;background:#F5B700;border-radius:5px;display:grid;place-items:center;font-size:19px}
${S} label{display:grid;gap:5px;font-size:14px;font-weight:600;color:#5C6975}
${S} input{font:inherit;color:#1D2733;background:#fff;border:1px solid #D2D8D5;border-radius:6px;padding:10px 12px;min-height:44px;width:100%;box-sizing:border-box;color-scheme:light}
${S} input:focus{outline:3px solid #F5B700;outline-offset:1px}
${S} button{font:inherit;font-weight:700;border:0;border-radius:6px;padding:11px;min-height:44px;background:#F5B700;color:#1D2733;cursor:pointer}
${S} button.link{background:none;padding:0;min-height:0;font-weight:600;color:#2F5F8A;justify-self:start;font-size:14px}
${S} button:disabled{opacity:.6}
${S} p.msg{margin:0;font-size:14px;min-height:20px;color:#B83227}${S} p.msg.ok{color:#2E7D4F}
${S} .note{color:#5C6975;font-size:14px;margin:-6px 0 0}</style>`;
    const BRAND = `<div class="b"><span class="m">${esc(o.mark || "B")}</span>${esc(o.app || "Bison")}</div>`;
    const done = (session, fresh) => { if (o.onSignedIn) o.onSignedIn(session, fresh); };
    function screen(html) {
      let el = document.getElementById(id);
      if (!el) { el = document.createElement("div"); el.id = id; document.body.appendChild(el); }
      el.innerHTML = STYLE + html;
      return el;
    }
    // A message survives the page reload that signing out causes, so "not allowed" notes are actually seen.
    function login(msg, ok) {
      try {
        if (msg) sessionStorage.setItem("bison_login_msg", JSON.stringify([msg, !!ok]));
        else { const kept = JSON.parse(sessionStorage.getItem("bison_login_msg") || "null"); if (kept) { [msg, ok] = kept; } }
      } catch (_) {}
      whenBody(() => {
        const el = screen(`<form autocomplete="on" novalidate>${BRAND}
${o.note ? `<p class="note">${esc(o.note)}</p>` : ""}
<label>Email<input name="email" type="email" autocomplete="username" required></label>
<label>Password<input name="pass" type="password" autocomplete="current-password" required></label>
<button name="go">Sign in</button><button type="button" class="link" name="forgot">Forgot your password?</button><p class="msg${ok ? " ok" : ""}" role="alert"></p></form>`);
        const f = el.querySelector("form"), m = el.querySelector(".msg");
        if (msg) m.textContent = msg;
        f.email.value = lastEmail();
        f.onsubmit = async (e) => {
          e.preventDefault();
          const email = f.email.value.trim();
          if (!email || !f.pass.value) { m.className = "msg"; m.textContent = "Type your email and password."; return; }
          f.go.disabled = true; f.go.textContent = "Signing in…"; m.textContent = "";
          const { data, error } = await sb.auth.signInWithPassword({ email, password: f.pass.value });
          f.go.disabled = false; f.go.textContent = "Sign in";
          if (error) { m.className = "msg"; m.textContent = "That email or password didn't work."; return; }
          lsSet(EMAIL, email);
          try { sessionStorage.removeItem("bison_login_msg"); } catch (_) {}
          done(data.session, true);
        };
        f.forgot.onclick = async () => {
          const email = f.email.value.trim();
          if (!email) { m.className = "msg"; m.textContent = "Type your email above first."; return; }
          await sb.auth.resetPasswordForEmail(email, { redirectTo: location.origin + location.pathname });
          m.className = "msg ok"; m.textContent = "If that email is on the team, a link to set a new password is on its way.";
        };
        setTimeout(() => (f.email.value ? f.pass : f.email).focus(), 50);
      });
    }
    function setPassword(session, kind) {
      whenBody(() => {
        const el = screen(`<form autocomplete="on" novalidate>${BRAND}
<p class="note">${kind === "invite" ? `Welcome! Choose a password for your Bison sign-in.` : "Choose a new password."}</p>
<input type="email" autocomplete="username" value="${esc(session.user.email || "")}" hidden>
<label>New password<input name="p1" type="password" autocomplete="new-password" minlength="8" required></label>
<label>Type it again<input name="p2" type="password" autocomplete="new-password" minlength="8" required></label>
<button name="go">Save password</button><p class="msg" role="alert"></p></form>`);
        const f = el.querySelector("form"), m = el.querySelector(".msg");
        f.onsubmit = async (e) => {
          e.preventDefault();
          const p1 = f.p1.value, p2 = f.p2.value;
          if (p1 !== p2) { m.textContent = "The two passwords don't match."; return; }
          if (p1.length < 8) { m.textContent = "Use at least 8 characters."; return; }
          f.go.disabled = true;
          const { error } = await sb.auth.updateUser({ password: p1 });
          f.go.disabled = false;
          if (error) { m.textContent = error.message || "Couldn't save the password."; return; }
          lsSet(EMAIL, session.user.email || "");
          history.replaceState(null, "", location.pathname + location.search);
          done(session, true);
        };
        setTimeout(() => f.p1.focus(), 50);
      });
    }
    // A screen with a message and a Sign out button (signed in, but not allowed here).
    function message(text) {
      whenBody(() => {
        const el = screen(`<form>${BRAND}<p class="note"></p><button type="button" name="out">Sign out</button></form>`);
        el.querySelector(".note").textContent = text;
        el.querySelector("form").out.onclick = () => sb.auth.signOut();
      });
    }
    const close = () => { const el = document.getElementById(id); if (el) el.remove(); };
    async function boot() {
      const { data } = await sb.auth.getSession();
      const s = data.session;
      if (s && (LINK_TYPE === "invite" || LINK_TYPE === "recovery")) return setPassword(s, LINK_TYPE);
      if (s) done(s, false); else login();
    }
    return { boot, login, message, close };
  }

  window.BisonHub = Object.freeze({ connect, callFn, parseJSON, sample, downloads, signIn, lsGet, lsSet, err, LINK_TYPE });
})();
