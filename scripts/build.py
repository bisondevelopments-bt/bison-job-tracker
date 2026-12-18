#!/usr/bin/env python3
"""Build the live site into ./site from app/tracker.html (the tracker as built in Claude).

Reads SUPABASE_URL, SUPABASE_ANON_KEY and TEAM_EMAIL from the environment
(GitHub repository variables in the deploy workflow). These are public by design.
"""
import json, os, re, shutil, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SITE = os.path.join(ROOT, "site")
SUPABASE_JS = "https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.118.0/dist/umd/supabase.js"
# Changes whenever the shared hub file or the adapter changes, so browsers pick up the new copy right away.
import hashlib
HUB_V = hashlib.sha256(b"".join(open(os.path.join(ROOT, f), "rb").read() for f in ("bison-hub.js", "jt-adapter.js"))).hexdigest()[:10]

url = os.environ.get("SUPABASE_URL", "").strip().rstrip("/")
anon = os.environ.get("SUPABASE_ANON_KEY", "").strip()
team = os.environ.get("TEAM_EMAIL", "").strip()
if not url or not anon:
    sys.exit("Set SUPABASE_URL and SUPABASE_ANON_KEY (GitHub: Settings > Secrets and variables > Actions > Variables).")

shutil.rmtree(SITE, ignore_errors=True)
os.makedirs(SITE)

# One version for the whole build. Open copies of the app (a tablet left on all day, a home-screen app) check
# version.json and reload themselves onto a new deploy, so nobody has to remember to refresh.
BUILD_V = hashlib.sha256(b"".join(open(os.path.join(ROOT, f), "rb").read() for f in (
    "app/tracker.html", "app/import.html", "app/people.html", "app/connect.html", "bison-hub.js", "jt-adapter.js", "sw.js"))).hexdigest()[:12]
UPDATER = """<script>window.JT_BUILD="__BUILD_V__";
(function(){
  // Reload onto a new version when it's safe: nothing typed in, no window open. Otherwise show a small bar to tap.
  var busy=function(){var a=document.activeElement;return !!(document.querySelector("dialog[open]")||window.JT_BUSY||(a&&/^(INPUT|TEXTAREA|SELECT)$/.test(a.tagName)&&a.type!=="checkbox"))};
  var go=function(v){try{var k="jtUpd"+v,n=+sessionStorage.getItem(k)||0;if(n>=2)return;sessionStorage.setItem(k,n+1)}catch(e){}
    var u=new URL(location.href);u.searchParams.set("v",v);location.replace(u.pathname+u.search+u.hash)};
  var bar=function(v){if(document.getElementById("jtUpdBar"))return;var b=document.createElement("button");b.id="jtUpdBar";b.type="button";
    b.textContent="A new version of the app is ready. Tap to update.";b.style.cssText="position:fixed;left:50%;bottom:16px;transform:translateX(-50%);z-index:99999;background:#F5B700;color:#1D2733;border:0;border-radius:10px;padding:12px 18px;font:700 15px system-ui,sans-serif;box-shadow:0 4px 16px rgba(0,0,0,.25);cursor:pointer";
    b.onclick=function(){go(v)};document.body.appendChild(b)};
  var check=function(){if(!navigator.onLine)return;fetch("version.json?t="+Date.now(),{cache:"no-store"}).then(function(r){return r.ok?r.json():null}).then(function(j){
    if(!j||!j.v||j.v===window.JT_BUILD)return;if(document.visibilityState==="visible"&&busy())bar(j.v);else go(j.v)}).catch(function(){})};
  setInterval(check,3*60*1000);setTimeout(check,20000);
  document.addEventListener("visibilitychange",function(){if(document.visibilityState==="visible")check()});
  window.addEventListener("online",check);window.addEventListener("pageshow",function(e){if(e.persisted)check()});
})();</script>
""".replace("__BUILD_V__", BUILD_V)

HEAD = f"""<meta name="theme-color" content="#1D2733">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="Job Tracker">
<link rel="manifest" href="manifest.webmanifest">
<link rel="apple-touch-icon" href="icon-180.png?v=2">
<link rel="icon" href="icon-192.png?v=2">
<script src="config.js"></script>
<script src="{SUPABASE_JS}"></script>
<script src="bison-hub.js?v={HUB_V}"></script>
<script src="jt-adapter.js?v={HUB_V}"></script>
"""

def page(src_name, out_name, update=True):
    html = open(os.path.join(ROOT, src_name), encoding="utf-8").read()
    # Uploaded files: Claude served them at /_blob/<id>; here sw.js serves them at blob/<id> (inside the site).
    html = html.replace("/_blob/", "blob/")
    # Wording that pointed people to Claude's own settings.
    html = html.replace("Open the tracker in Claude and allow it to ask Claude when prompted.", "The assistant isn't available right now. Try again in a minute.")
    html = html.replace("Connect the Bison Gmail in claude.ai settings.", "Check the Gmail app password in the server settings.")
    if "</head>" not in html:
        sys.exit(f"{src_name}: no </head> found")
    html = html.replace("</head>", (UPDATER if update else "") + HEAD + "</head>", 1)
    open(os.path.join(SITE, out_name), "w", encoding="utf-8").write(html)

page("app/tracker.html", "index.html")
page("app/import.html", "import.html", update=False)  # never reload in the middle of an import
page("app/people.html", "people.html")
page("app/connect.html", "connect.html")

open(os.path.join(SITE, "config.js"), "w").write(
    "window.JT_CONFIG=" + json.dumps({"url": url, "anon": anon, "teamEmail": team}) + ";\n")
for f in ("bison-hub.js", "jt-adapter.js", "sw.js"):
    shutil.copy(os.path.join(ROOT, f), SITE)
for f in os.listdir(os.path.join(ROOT, "static")):
    shutil.copy(os.path.join(ROOT, "static", f), SITE)
json.dump({
    "name": "Bison Job Tracker", "short_name": "Job Tracker", "start_url": "./", "scope": "./",
    "display": "standalone", "background_color": "#1D2733", "theme_color": "#1D2733",
    "icons": [{"src": "icon-192.png?v=2", "sizes": "192x192", "type": "image/png"},
              {"src": "icon-512.png?v=2", "sizes": "512x512", "type": "image/png"}],
}, open(os.path.join(SITE, "manifest.webmanifest"), "w"))
json.dump({"v": BUILD_V}, open(os.path.join(SITE, "version.json"), "w"))
open(os.path.join(SITE, ".nojekyll"), "w").close()
print("Built", sorted(os.listdir(SITE)))
