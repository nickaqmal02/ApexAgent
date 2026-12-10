#!/usr/bin/env python3
"""Builds the one public report page (cloud/site/app/index.html) from the same template the Mac uses.

The template's main script expects `const D = __DATA__;`. On the web there is no data at build time,
so the main script is parked as text, and a small loader fetches /data/<id>.json for the id in the
address, then runs it. A missing or stopped link shows "This link is not active".
Run by the CDK app before every synth/deploy; safe to run by hand.
"""
import base64
import hashlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "scripts" / "study_report_template.html"
OUT = Path(__file__).resolve().parent / "site" / "app" / "index.html"

LOADER = """<script>
// The viewer's chosen theme (the switch in the page keeps it in this browser) is put on before the
// report is fetched, so the page is not drawn in the other theme while the data is on its way.
try { const v = localStorage.getItem("kaizenotch-report-theme"); if (v === "light" || v === "dark") document.documentElement.setAttribute("data-theme", v); } catch (_) {}
try { const v = localStorage.getItem("kaizenotch-report-style"); if (v === "notion" || v === "pencil") document.documentElement.setAttribute("data-style", v); } catch (_) {}
(async () => {
  const id = location.pathname.split("/").filter(Boolean).pop() || "";
  let data = null, loaded = "";
  if (/^[A-Za-z0-9]{12}$/.test(id)) {
    try { const r = await fetch(`/data/${id}.json`, {cache: "no-cache"}); if (r.ok) { loaded = await r.text(); data = JSON.parse(loaded); } } catch (_) {}
  }
  if (!data) {
    document.title = "Link not active";
    document.body.innerHTML = '<div class="wrap" style="padding-top:18vh;text-align:center"><h1>This link is not active</h1>'
      + '<p class="foot">The owner stopped sharing, or the link is mistyped.</p></div>';
    return;
  }
  window.__REPORT__ = data;
  const s = document.createElement("script");
  s.textContent = document.getElementById("report-main").textContent;
  document.body.appendChild(s);

  // ---- live: what the owner is doing right now, and a fresh report when it changes ----
  // Everything read from the status file is written with textContent, never as markup.
  const css = document.createElement("style");
  css.textContent = "@keyframes livepulse{0%{box-shadow:0 0 0 0 var(--lc)}70%{box-shadow:0 0 0 9px transparent}100%{box-shadow:0 0 0 0 transparent}}"
    + "#live{position:sticky;top:10px;z-index:60;display:none;align-items:center;gap:11px;margin:0 0 14px;padding:12px 15px;border-radius:18px;"
    + "background:var(--glass,#fff);border:1px solid var(--glass-edge,#0002);-webkit-backdrop-filter:blur(18px);backdrop-filter:blur(18px);"
    + "box-shadow:var(--glass-shadow,0 6px 20px #0002);font:600 15px var(--text,system-ui);color:var(--ink);--lc:var(--green)}"
    + "#live i{flex:none;width:10px;height:10px;border-radius:50%;background:var(--lc);animation:livepulse 1.6s ease-out infinite}"
    + "#live.still i{animation:none;opacity:.6}"
    + "#live span{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}"
    + "#live small{display:block;font:500 12px var(--text,system-ui);color:var(--ink2);margin-top:1px}"
    + "#live b{font:700 20px var(--round,system-ui);font-variant-numeric:tabular-nums}";
  document.head.appendChild(css);
  const live = document.createElement("div"); live.id = "live"; live.setAttribute("role", "status");
  const dot = document.createElement("i"), label = document.createElement("span"), sub = document.createElement("small"), clock = document.createElement("b");
  live.append(dot, label, clock);
  const wrap = document.querySelector(".wrap") || document.body;
  wrap.insertBefore(live, wrap.firstChild);

  let now = null, active = false;
  const mmss = (sec) => { sec = Math.max(0, Math.ceil(sec)); return String(Math.floor(sec / 60)).padStart(2, "0") + ":" + String(sec % 60).padStart(2, "0"); };
  function draw() {
    const n = now, t = Date.now() / 1000;
    let show = false;
    if (n && typeof n === "object" && typeof n.updatedAt === "number" && typeof n.remaining === "number") {
      const paused = n.state === "paused";
      const left = n.remaining - (paused ? 0 : t - n.updatedAt);
      // a status nobody ended (the computer went to sleep) fades out by itself
      show = ((n.state === "running" || n.state === "break") && left > -30) || (paused && t - n.updatedAt < 3 * 3600);
      if (show) {
        const name = typeof n.name === "string" ? n.name : "Something";
        label.textContent = n.state === "break" ? "On a break" : name;
        sub.textContent = n.state === "break" ? "after " + name : paused ? "Paused" : (typeof n.detail === "string" && n.detail ? n.detail + " · " : "") + "doing this now";
        label.appendChild(sub);
        clock.textContent = mmss(left);
        live.classList.toggle("still", paused);
        live.style.setProperty("--lc", n.state === "break" ? "var(--blue)" : /^#[0-9a-f]{6}$/i.test(n.color || "") ? n.color : "var(--green)");
      }
    }
    live.style.display = show ? "flex" : "none";
    if (active && !show) setTimeout(checkReport, 6000);      // it just ended: the report is about to change
    active = show;
  }
  async function pollNow() {
    if (document.hidden) return;
    try { const r = await fetch(`/data/${id}.now.json`, {cache: "no-store"}); now = r.ok ? await r.json() : null; } catch (_) {}
    draw();
  }
  // The report itself: when the copy on the server is no longer the one on screen, load the new one
  async function checkReport() {
    if (document.hidden) return;
    try {
      const r = await fetch(`/data/${id}.json`, {cache: "no-cache"});
      if (r.status === 403 || r.status === 404 || (r.ok && (await r.text()) !== loaded)) location.reload();
    } catch (_) {}
  }
  pollNow();
  setInterval(pollNow, 5000);
  setInterval(draw, 1000);
  setInterval(checkReport, 15000);
  document.addEventListener("visibilitychange", () => { if (!document.hidden) { pollNow(); checkReport(); } });
})();
</script>"""


# The one outside address the page may ask: the quotes service behind "New quote" (see the template)
QUOTES_API = "https://api.quotable.kurokeita.dev"


def _hash(script_text):
    return "'sha256-" + base64.b64encode(hashlib.sha256(script_text.encode()).digest()).decode() + "'"


# Only the page's own two scripts may run (named by their hashes): anything a shared report's data
# manages to put into the page - a <script>, an onerror=, a link to another site's code - is refused
# by the browser. The page may only fetch from its own address.
def _policy(loader_text, main_text):
    return ("default-src 'none'; "
            f"script-src {_hash(loader_text)} {_hash(main_text)}; "
            "style-src 'unsafe-inline'; img-src 'self' data:; "
            f"connect-src 'self' {QUOTES_API}; "   # the "New quote" button asks this one site, nothing else
            "base-uri 'none'; form-action 'none'")


def build():
    html = SRC.read_text()
    marker = "<script>\nconst D = __DATA__;"
    assert html.count(marker) == 1, "template changed: update cloud/build_site.py"
    html = html.replace(marker, '<script type="text/plain" id="report-main">\nconst D = window.__REPORT__;')
    end = html.rindex("</script>")
    start = html.index('id="report-main">') + len('id="report-main">')
    main_text = html[start:end]
    loader_text = LOADER[len("<script>"):-len("</script>")]
    html = html[:end + len("</script>")] + "\n" + LOADER + html[end + len("</script>"):]
    head = '<meta charset="utf-8">'
    assert html.count(head) == 1, "template changed: update cloud/build_site.py"
    html = html.replace(head, head + f'\n<meta http-equiv="Content-Security-Policy" content="{_policy(loader_text, main_text)}">')
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(html)
    return OUT


PEOPLE_SRC = Path(__file__).resolve().parent / "people_page.html"
PEOPLE_OUT = OUT.parent / "people.html"


# The people page (/people): one small script, named by its hash; it may only ask its own address.
def build_people():
    html = PEOPLE_SRC.read_text()
    assert html.count("<script>") == 1 and html.count("</script>") == 1, "people page: exactly one script"
    script = html[html.index("<script>") + len("<script>"):html.index("</script>")]
    head = '<meta charset="utf-8">'
    assert html.count(head) == 1
    policy = (f"default-src 'none'; script-src {_hash(script)}; style-src 'unsafe-inline'; "
              "connect-src 'self'; base-uri 'none'; form-action 'none'")
    PEOPLE_OUT.parent.mkdir(parents=True, exist_ok=True)
    PEOPLE_OUT.write_text(html.replace(head, head + f'\n<meta http-equiv="Content-Security-Policy" content="{policy}">'))
    return PEOPLE_OUT


if __name__ == "__main__":
    print(f"wrote {build().relative_to(ROOT)}")
    print(f"wrote {build_people().relative_to(ROOT)}")
