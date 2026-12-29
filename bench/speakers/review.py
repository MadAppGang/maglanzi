"""A page to name the voices of the golden set by ear: http://127.0.0.1:8767

Plays clips of every voice and saves the answers to private/people.json as they are given.
Only this Mac can open it. Run with: python3 -I review.py
"""
import datetime, html, http.server, json, pathlib

HERE = pathlib.Path(__file__).resolve().parent
PRIVATE = HERE / "private"
ANSWERS = PRIVATE / "people.json"
SHOWN = 5

PAGE = """<!doctype html><html lang="en"><meta charset="utf-8"><title>Whose voice is this?</title>
<style>
:root{color-scheme:light dark}
body{font:15px/1.5 -apple-system,sans-serif;max-width:760px;margin:32px auto;padding:0 20px}
h1{font-size:24px;margin:0 0 4px} .hint{opacity:.7;margin:0 0 24px}
section{border:1px solid color-mix(in srgb,currentColor 18%%,transparent);border-radius:12px;padding:16px 18px;margin:0 0 16px}
section.done{border-color:#2e9e5b} h2{font-size:16px;margin:0} .when{opacity:.65;font-size:13px;margin-bottom:10px}
.clip{display:flex;gap:12px;align-items:center;margin:6px 0} audio{height:32px;flex:1;min-width:0}
.said{opacity:.75;font-size:13px;margin:8px 0 12px;max-height:5.6em;overflow:auto}
input[type=text]{font:inherit;padding:6px 10px;width:240px} label{white-space:nowrap;font-size:13px}
.row{display:flex;gap:16px;align-items:center;flex-wrap:wrap} #left{position:sticky;top:0;padding:8px 0;background:Canvas;font-weight:600}
</style><h1>Whose voice is this?</h1>
<p class="hint">Listen, then type the name. Use the same spelling for the same person in every meeting. Tick a clip if it is somebody else. Answers save by themselves.</p>
<div id="left" role="status"></div><datalist id="names">%s</datalist>%s
<script>
function save(s){const a={name:s.querySelector('[type=text]').value.trim(),skip:s.querySelector('.skip').checked,
 wrong:[...s.querySelectorAll('.wrong:checked')].map(c=>c.value)};
 s.classList.toggle('done',!!a.name||a.skip);count();
 fetch('/',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({voice:s.id,answer:a})}).then(r=>{if(!r.ok)throw 0}).catch(()=>{document.getElementById('left').textContent='Not saved: the page lost its server. Restart it, then reload.'})}
function count(){const n=document.querySelectorAll('section:not(.done)').length;document.getElementById('left').textContent=n?n+' voices left':'All voices named. You can close this page.'}
document.querySelectorAll('section').forEach(s=>s.addEventListener('change',()=>save(s)));count();
</script></html>"""


def page():
    clips, voices = json.loads((PRIVATE / "clips.json").read_text()), json.loads((PRIVATE / "voices.json").read_text())
    answers = json.loads(ANSWERS.read_text()) if ANSWERS.exists() else {}
    names, sections = {a["name"] for a in answers.values() if a["name"]}, []
    for voice in voices.values():
        names.update(voice["people"])
    names = sorted(n for n in names if n)
    for key, voice in sorted(voices.items(), key=lambda v: (v[1]["start"], v[0])):
        own = sorted((c for c in clips if c["voice"] == key), key=lambda c: -c["seconds"])[:SHOWN]
        given = answers.get(key, {"name": "", "skip": False, "wrong": []})
        when = datetime.datetime.fromtimestamp(voice["start"] + 978307200).strftime("%A %d %B, %H:%M")
        rows = "".join('<div class="clip"><audio controls preload="none" src="/clips/%s"></audio><label><input type="checkbox" class="wrong" value="%s"%s> Someone else</label></div>'
                       % (c["file"], c["file"], " checked" if c["file"] in given["wrong"] else "") for c in own)
        said = " … ".join(html.escape(text) for _, text in voice["said"][:6])
        sections.append('<section id="%s"%s><h2>%s</h2><div class="when">%s · %s</div>%s<div class="said">%s</div><div class="row"><label>Name <input type="text" list="names" value="%s" placeholder="%s"></label><label><input type="checkbox" class="skip"%s> More than one person, or not a colleague</label></div></section>'
                        % (key, ' class="done"' if given["name"] or given["skip"] else "", html.escape(voice["meeting"]), when,
                           "your microphone" if voice["track"] == "me" else "the other side", rows, said, html.escape(given["name"]),
                           "", " checked" if given["skip"] else ""))
    return (PAGE % ("".join('<option value="%s">' % html.escape(n) for n in names), "".join(sections))).encode()


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, status, kind, data):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/":
            return self.reply(200, "text/html; charset=utf-8", page())
        file = PRIVATE / "clips" / pathlib.PurePosixPath(self.path).name
        if self.path.startswith("/clips/") and file.is_file():
            return self.reply(200, "audio/wav", file.read_bytes())
        self.reply(404, "text/plain", b"not here")

    def do_POST(self):
        # A page of another site cannot send this content type without asking first, and is never allowed to.
        if self.headers.get("Content-Type") != "application/json" or self.headers.get("Host") != "127.0.0.1:8767":
            return self.reply(403, "text/plain", b"no")
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        answers = json.loads(ANSWERS.read_text()) if ANSWERS.exists() else {}
        answers[body["voice"]] = body["answer"]
        ANSWERS.write_text(json.dumps(answers, ensure_ascii=False, indent=1), encoding="utf-8")
        self.reply(200, "application/json", b"{}")

    def log_message(self, *_):
        pass


http.server.HTTPServer(("127.0.0.1", 8767), Handler).serve_forever()
