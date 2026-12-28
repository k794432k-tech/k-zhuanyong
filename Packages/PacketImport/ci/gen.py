# 生成各种格式的测试文件（按各工具的导出格式）
import base64, gzip, json, sys, zipfile, os
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
b64 = lambda b: base64.b64encode(b).decode()

# HAR：Chrome 风格，含 base64 二进制、压缩的 base64、WebSocket、postData
har = {"log": {"version": "1.2", "creator": {"name": "WebInspector", "version": "537.36"}, "entries": [
    {"startedDateTime": "2026-12-28T10:00:00.123Z", "time": 45.6, "_resourceType": "fetch",
     "request": {"method": "POST", "url": "https://api.example.com/v1/login?x=1", "httpVersion": "HTTP/2",
                 "headers": [{"name": "content-type", "value": "application/json"}, {"name": "cookie", "value": "sid=abc"}],
                 "postData": {"mimeType": "application/json", "text": "{\"user\":\"张三\"}"}},
     "response": {"status": 200, "statusText": "OK", "httpVersion": "HTTP/2",
                  "headers": [{"name": "content-type", "value": "application/json; charset=utf-8"}],
                  "content": {"size": 15, "mimeType": "application/json", "text": "{\"token\":\"T1\"}"}}},
    {"startedDateTime": "2026-12-28T10:00:01.000+08:00", "time": 10, "_resourceType": "image",
     "request": {"method": "GET", "url": "https://cdn.example.com/a.png", "headers": []},
     "response": {"status": 200, "statusText": "", "headers": [{"name": "Content-Type", "value": "image/png"}],
                  "content": {"size": 8, "mimeType": "image/png", "encoding": "base64", "text": b64(b"\x89PNG\r\n\x1a\n")}}},
    {"startedDateTime": "2026-12-28T10:00:02Z", "time": 5,
     "request": {"method": "GET", "url": "https://example.com/gz", "headers": []},
     "response": {"status": 200, "headers": [{"name": "Content-Encoding", "value": "gzip"}],
                  "content": {"mimeType": "text/plain", "encoding": "base64", "text": b64(gzip.compress(b"har-gzip-raw"))}}},
    {"startedDateTime": "2026-12-28T10:00:03Z", "time": 1000, "_resourceType": "websocket",
     "request": {"method": "GET", "url": "wss://ws.example.com/socket", "headers": []},
     "response": {"status": 101, "statusText": "Switching Protocols", "headers": [], "content": {"mimeType": ""}},
     "_webSocketMessages": [{"type": "send", "time": 1798452003.5, "opcode": 1, "data": "ping-1"},
                            {"type": "receive", "time": 1798452003.6, "opcode": 1, "data": "pong-1"}]},
    {"startedDateTime": "2026-12-28T10:00:04Z", "time": -1,
     "request": {"method": "GET", "url": "https://blocked.example.com/", "headers": []},
     "response": {"status": 0, "statusText": "", "headers": [], "content": {"mimeType": ""}, "_error": "net::ERR_BLOCKED_BY_CLIENT"}},
]}}
json.dump(har, open(f"{out}/chrome.har", "w"), ensure_ascii=False)

# Charles JSON 会话
chls = [
    {"status": "COMPLETE", "method": "GET", "protocolVersion": "HTTP/1.1", "scheme": "https", "host": "www.example.com",
     "actualPort": 443, "path": "/search", "query": "q=charles", "tunnel": False,
     "times": {"start": "2026-12-28T10:00:00.000+08:00"}, "durations": {"total": 120},
     "request": {"header": {"firstLine": "GET /search?q=charles HTTP/1.1", "headers": [{"name": "Host", "value": "www.example.com"}]}},
     "response": {"status": 200, "mimeType": "text/html", "contentEncoding": "gzip",
                  "header": {"firstLine": "HTTP/1.1 200 OK", "headers": [{"name": "Content-Type", "value": "text/html"}]},
                  "body": {"text": "<html>charles-body</html>", "charset": "UTF-8", "decoded": True}}},
    {"status": "COMPLETE", "method": "POST", "scheme": "http", "host": "10.0.0.5", "actualPort": 8080, "path": "/upload",
     "request": {"header": {"headers": [{"name": "Content-Type", "value": "application/octet-stream"}]},
                 "body": {"encoded": True, "encoding": "base64", "text": b64(b"\x00\x01\x02binary")}},
     "response": {"status": 201, "header": {"firstLine": "HTTP/1.1 201 Created", "headers": []}, "mimeType": "text/plain",
                  "body": {"text": "created"}}},
]
json.dump(chls, open(f"{out}/session.chlsj", "w"), ensure_ascii=False)

# Burp Suite XML（请求/响应 base64，响应是 chunked + gzip）
req = b"POST /api/item?id=7 HTTP/1.1\r\nHost: shop.example.com\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 13\r\n\r\nname=%E4%B8%AD"
gz = gzip.compress(b'{"ok":true,"burp":1}')
chunked = b"%x\r\n" % 10 + gz[:10] + b"\r\n" + b"%x\r\n" % (len(gz) - 10) + gz[10:] + b"\r\n0\r\n\r\n"
res = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n" + chunked
burp = f"""<?xml version="1.0"?>
<!DOCTYPE items [
<!ELEMENT items (item*)>
]>
<items burpVersion="2024.1" exportTime="Mon Dec 28 10:00:00 CST 2026">
  <item>
    <time>Mon Dec 28 10:00:00 CST 2026</time>
    <url><![CDATA[https://shop.example.com/api/item?id=7]]></url>
    <host ip="93.184.216.34">shop.example.com</host>
    <port>443</port>
    <protocol>https</protocol>
    <method><![CDATA[POST]]></method>
    <path><![CDATA[/api/item?id=7]]></path>
    <extension>null</extension>
    <request base64="true"><![CDATA[{b64(req)}]]></request>
    <status>200</status>
    <responselength>{len(res)}</responselength>
    <mimetype>JSON</mimetype>
    <response base64="true"><![CDATA[{b64(res)}]]></response>
    <comment>测试备注</comment>
  </item>
  <item>
    <time>Mon Dec 28 10:00:05 CST 2026</time>
    <url><![CDATA[http://plain.example.com/]]></url>
    <host ip="1.2.3.4">plain.example.com</host>
    <port>80</port>
    <protocol>http</protocol>
    <method><![CDATA[GET]]></method>
    <path><![CDATA[/]]></path>
    <extension>null</extension>
    <request base64="false"><![CDATA[GET / HTTP/1.1
Host: plain.example.com

]]></request>
    <status></status>
    <responselength></responselength>
    <mimetype></mimetype>
    <response base64="false"></response>
    <comment></comment>
  </item>
</items>
"""
open(f"{out}/burp.xml", "w").write(burp)

# Fiddler .saz
with zipfile.ZipFile(f"{out}/fiddler.saz", "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("[Content_Types].xml", "<Types/>")
    z.writestr("raw/01_c.txt", b"GET http://fiddler.example.com/page HTTP/1.1\r\nHost: fiddler.example.com\r\n\r\n")
    z.writestr("raw/01_s.txt", b"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: 12\r\n\r\nfiddler-page")
    z.writestr("raw/01_m.xml", '<Session SID="1"><SessionTimers ClientConnected="2026-12-28T10:00:00.0000000+08:00" ClientBeginRequest="2026-12-28T10:00:00.1000000+08:00" ClientDoneResponse="2026-12-28T10:00:00.3500000+08:00" /></Session>')
    z.writestr("raw/02_c.txt", b"POST /api HTTP/1.1\r\nHost: secure.example.com\r\nContent-Length: 4\r\n\r\nabcd")
    z.writestr("raw/02_s.txt", b"HTTP/1.1 204 No Content\r\n\r\n")
    z.writestr("raw/02_m.xml", '<Session SID="2"><SessionTimers ClientBeginRequest="2026-12-28T10:00:01.0000000+08:00" /><SessionFlags><SessionFlag N="https-Client-Version" V="Tls12" /></SessionFlags></Session>')

# Chrome「复制为 cURL (bash)」，两条
curl = r"""curl 'https://api.example.com/graphql' \
  -H 'accept: */*' \
  -H 'content-type: application/json' \
  -b 'sid=xyz; theme=dark' \
  --data-raw $'{"query":"{ me { name } }","v":"\u4e2d\'x"}' \
  --compressed
curl "http://example.com/form" -X PUT -H "X-Token: a\"b" -d 'a=1' -d 'b=2' -u user:pass
"""
open(f"{out}/curl.txt", "w").write(curl)

# 粘贴的原始报文（LF 换行，请求 + 响应 + 第二个请求）
raw = """GET /index.html HTTP/1.1
Host: raw.example.com
User-Agent: test

HTTP/1.1 200 OK
Content-Type: text/html

<html>raw-resp</html>

POST /submit HTTP/1.1
Host: raw.example.com
Content-Type: text/plain

line1
line2
"""
open(f"{out}/raw.txt", "w").write(raw)
