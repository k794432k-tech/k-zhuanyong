# 检查解析结果是否和实际发送的内容一致
import base64, gzip, json, subprocess, sys
BIN, DIR, PORT = sys.argv[1], sys.argv[2], sys.argv[3]
fails, passes = [], 0

def run(files, text=False):
    args = [BIN] + (["--text"] if text else []) + [f"{DIR}/{f}" for f in files]
    out = subprocess.run(args, capture_output=True, text=True, timeout=120)
    if out.returncode != 0:
        fails.append(f"checker 退出码 {out.returncode}: {out.stderr[-2000:]}")
        return {}
    return {json.loads(l)["file"]: json.loads(l) for l in out.stdout.splitlines() if l.strip()}

def check(name, cond, why=""):
    global passes
    if cond: passes += 1
    else: fails.append(f"{name}: {why}")

def body(p, k="resBody"):
    v = p.get(k)
    return base64.b64decode(v) if v else b""

def find(r, frag, method=None):
    for p in r.get("packets", []):
        if frag in p["url"] and (method is None or p["method"] == method):
            return p
    return None

def hdr(p, name, key="reqHeaders"):
    for n, v in p[key]:
        if n.lower() == name.lower(): return v
    return None

BIG = "".join("line %d 中文内容\n" % i for i in range(30000)).encode()
POSTBIN = open(f"{DIR}/post.bin", "rb").read()

# ---- pcap / pcapng ----
res = run(["lo.pcap", "lo.pcapng", "any.pcap"])
for f in ["lo.pcap", "lo.pcapng", "any.pcap"]:
    r = res.get(f, {})
    if "error" in r: fails.append(f"{f}: {r['error']}"); continue
    check(f + ".format", r.get("format", "").startswith("pcap"), r.get("format"))
    P = lambda path, m=None: find(r, f"127.0.0.1:{PORT}{path}", m)
    p = P("/plain", "GET")
    check(f + ".plain", p and p["status"] == 200 and body(p) == b"hello-plain", json.dumps(p, ensure_ascii=False)[:500] if p else "没找到 /plain")
    p = P("/gzip")
    check(f + ".gzip", p and body(p) == b"gzip-ok " * 200, (p or {}).get("resText") or "没找到")
    p = P("/chunked")
    check(f + ".chunked", p and body(p) == b"chunk-1 chunk-2 chunk-3", (p or {}).get("resText") or "没找到")
    p = P("/big")
    check(f + ".big", p and body(p) == BIG, f"长度 {len(body(p)) if p else None} 应为 {len(BIG)}; note={p and p.get('note')}")
    p = P("/echo", "POST")
    posts = [x for x in r.get("packets", []) if x["method"] == "POST"]
    small = next((x for x in posts if body(x, "reqBody") == "a=1&b=中文".encode()), None)
    check(f + ".post", small and body(small) == "echo:a=1&b=中文".encode(), json.dumps([ (x["status"], x["resText"]) for x in posts], ensure_ascii=False))
    big = next((x for x in posts if body(x, "reqBody") == POSTBIN), None)
    check(f + ".expect100", big and big["status"] == 200 and body(big) == b"echo:" + POSTBIN,
          json.dumps([(x["status"], len(body(x, 'reqBody')), len(body(x))) for x in posts]))
    heads = [x for x in r.get("packets", []) if x["method"] == "HEAD"]
    check(f + ".head", len(heads) == 1 and heads[0]["status"] == 200 and not heads[0]["resBody"], str(heads)[:300])
    p = P("/ws")
    ws = (p or {}).get("ws", [])
    check(f + ".ws", p and p["status"] == 101 and p["url"].startswith("ws://")
          and [m["data"] for m in ws if m["dir"] == "in"][:2] == ["ws-hello-服务器", "echo:ws-client-客户端"]
          and any(m["dir"] == "out" and m["data"] == "ws-client-客户端" for m in ws)
          and any(m["dir"] == "close" for m in ws), json.dumps(p, ensure_ascii=False)[:800] if p else "没找到 /ws")
    check(f + ".timing", all(x["start"] > 1.7e9 for x in r.get("packets", [])) and all(x["duration"] >= 0 for x in r.get("packets", []) if x["status"]), "时间不对")
    check(f + ".count", len(r.get("packets", [])) == 8, f"共 {len(r.get('packets', []))} 条: " + ", ".join(x['method'] + ' ' + x['url'] for x in r.get('packets', [])))
    check(f + ".client", all(x.get("client", "").startswith("127.0.0.1:") and x.get("server") == f"127.0.0.1:{PORT}" for x in r.get("packets", [])), "地址不对")

# ---- 其他格式 ----
r = run(["chrome.har", "session.chlsj", "burp.xml", "fiddler.saz"])
h = r.get("chrome.har", {})
check("har.format", h.get("format", "").startswith("HAR"), h.get("error") or h.get("format"))
p = find(h, "/v1/login")
check("har.post", p and p["method"] == "POST" and body(p, "reqBody").decode() == '{"user":"张三"}' and body(p) == b'{"token":"T1"}' and p["duration"] == 46 and p["resourceType"] == "fetch", str(p)[:400])
p = find(h, "a.png")
check("har.binary", p and body(p) == b"\x89PNG\r\n\x1a\n" and p["mime"] == "image/png", str(p)[:300])
p = find(h, "/gz")
check("har.gzipbase64", p and body(p) == b"har-gzip-raw", str(p)[:300])
p = find(h, "socket")
check("har.ws", p and [m["data"] for m in p["ws"]] == ["ping-1", "pong-1"] and p["ws"][0]["dir"] == "out", str(p)[:300])
p = find(h, "blocked")
check("har.error", p and p["error"] == "net::ERR_BLOCKED_BY_CLIENT", str(p)[:300])
from datetime import datetime
d1 = datetime.fromisoformat("2026-12-28T10:00:00.123+00:00").timestamp()
d2 = datetime.fromisoformat("2026-12-28T10:00:01.000+08:00").timestamp()
check("har.dates", find(h, "login") and abs(find(h, "login")["start"] - d1) < 0.01 and abs(find(h, "a.png")["start"] - d2) < 0.01, "日期解析不对")

c = r.get("session.chlsj", {})
p = find(c, "search")
check("charles.get", p and p["url"] == "https://www.example.com/search?q=charles" and body(p) == b"<html>charles-body</html>" and p["duration"] == 120 and p["statusText"] == "OK", str(c)[:500])
p = find(c, "upload")
check("charles.post", p and p["url"] == "http://10.0.0.5:8080/upload" and body(p, "reqBody") == b"\x00\x01\x02binary" and p["status"] == 201, str(p)[:300])

b = r.get("burp.xml", {})
p = find(b, "/api/item")
check("burp.req", p and p["method"] == "POST" and body(p, "reqBody") == b"name=%E4%B8%AD" and hdr(p, "Host") == "shop.example.com", str(b)[:600])
check("burp.res", p and p["status"] == 200 and body(p) == b'{"ok":true,"burp":1}' and "测试备注" in (p.get("note") or ""), str(p)[:600])
p = find(b, "plain.example.com")
check("burp.noresponse", p and p["status"] == 0 and p["method"] == "GET", str(p)[:300])

s = r.get("fiddler.saz", {})
p = find(s, "fiddler.example.com/page")
check("saz.get", p and body(p) == b"fiddler-page" and p["duration"] == 250, str(s)[:500])
p = find(s, "/api")
check("saz.https", p and p["url"] == "https://secure.example.com/api" and body(p, "reqBody") == b"abcd" and p["status"] == 204, str(p)[:300])

t = run(["curl.txt", "raw.txt"], text=True)
c = t.get("curl.txt", {})
p = find(c, "graphql")
check("curl.chrome", p and p["method"] == "POST" and body(p, "reqBody").decode() == '{"query":"{ me { name } }","v":"中\'x"}'
      and hdr(p, "Cookie") == "sid=xyz; theme=dark" and hdr(p, "content-type") == "application/json", str(c)[:600])
p = find(c, "/form")
check("curl.put", p and p["method"] == "PUT" and body(p, "reqBody") == b"a=1&b=2" and hdr(p, "X-Token") == 'a"b'
      and hdr(p, "Authorization") == "Basic dXNlcjpwYXNz", str(p)[:400])
w = t.get("raw.txt", {})
ps = w.get("packets", [])
check("raw.pairs", len(ps) == 2 and ps[0]["url"] == "https://raw.example.com/index.html" and ps[0]["status"] == 200
      and body(ps[0]) == b"<html>raw-resp</html>" and ps[1]["method"] == "POST" and body(ps[1], "reqBody") == b"line1\nline2", str(w)[:700])

msg = f"抓包导入测试：通过 {passes} 项，失败 {len(fails)} 项"
print(msg)
for f in fails: print("FAIL", f)
detail = "\n".join(["FAIL " + f[:1500] for f in fails])
print("::%s::%s" % ("notice" if not fails else "error", (msg + "\n" + detail).replace("%", "%25").replace("\r", "").replace("\n", "%0A")))
sys.exit(1 if fails else 0)
