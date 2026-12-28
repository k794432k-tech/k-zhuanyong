import json, os, struct, sys, zipfile
out = sys.argv[1]; os.makedirs(out, exist_ok=True)

# 一个内容脚本扩展（MV3，带 i18n、css、web_accessible_resources、静态 DNR 规则）
extdir = out + "/ext"
os.makedirs(extdir + "/_locales/en", exist_ok=True)
os.makedirs(extdir + "/img", exist_ok=True)
manifest = {
    "manifest_version": 3,
    "name": "__MSG_extName__",
    "version": "1.2.3",
    "description": "__MSG_extDesc__",
    "default_locale": "en",
    "content_scripts": [
        {"matches": ["*://*.example.com/*", "https://test.org/*"],
         "exclude_matches": ["*://*.example.com/admin/*"],
         "js": ["lib.js", "main.js"], "css": ["style.css"],
         "run_at": "document_end", "all_frames": True},
        {"matches": ["<all_urls>"], "js": ["all.js"], "run_at": "document_start"}
    ],
    "web_accessible_resources": [{"resources": ["img/icon.png"], "matches": ["<all_urls>"]}],
    "background": {"service_worker": "bg.js"},
    "action": {"default_popup": "popup.html"},
    "host_permissions": ["*://*.example.com/*"],
    "declarative_net_request": {"rule_resources": [{"id": "r", "enabled": True, "path": "rules.json"}]},
    # 故意加注释和尾逗号在原始文本里（下面手写）
}
# 手写 manifest 带注释/尾逗号，测试容错解析
manifest_text = """{
  // 这是注释
  "manifest_version": 3,
  "name": "__MSG_extName__",
  "version": "1.2.3",
  "description": "__MSG_extDesc__",
  "default_locale": "en",
  "content_scripts": [
    {"matches": ["*://*.example.com/*", "https://test.org/*"],
     "exclude_matches": ["*://*.example.com/admin/*"],
     "js": ["lib.js", "main.js"], "css": ["style.css"],
     "run_at": "document_end", "all_frames": true,},
    {"matches": ["<all_urls>"], "js": ["all.js"], "run_at": "document_start"}
  ],
  "web_accessible_resources": [{"resources": ["img/icon.png"], "matches": ["<all_urls>"]}],
  "background": {"service_worker": "bg.js"},
  "action": {"default_popup": "popup.html"},
  "host_permissions": ["*://*.example.com/*"],
  "declarative_net_request": {"rule_resources": [{"id": "r", "enabled": true, "path": "rules.json"}]},
}
"""
open(extdir + "/manifest.json", "w").write(manifest_text)
open(extdir + "/lib.js", "w").write("var LIB=1;\n")
open(extdir + "/main.js", "w").write("console.log('main', LIB, chrome.runtime.getURL('img/icon.png'));\n")
open(extdir + "/all.js", "w").write("document.title += ' [ext]';\n")
open(extdir + "/style.css", "w").write(".ad{display:none!important}\n")
open(extdir + "/bg.js", "w").write("// service worker\n")
open(extdir + "/popup.html", "w").write("<html></html>")
open(extdir + "/img/icon.png", "wb").write(b"\x89PNG\r\n\x1a\n")
json.dump({"extName": {"message": "测试扩展"}, "extDesc": {"message": "一个测试用的扩展"}},
          open(extdir + "/_locales/en/messages.json", "w"), ensure_ascii=False)
# 静态 DNR 规则
dnr = [
    {"id": 1, "priority": 1, "action": {"type": "block"},
     "condition": {"urlFilter": "||ads.example.com^", "resourceTypes": ["script", "image"]}},
    {"id": 2, "priority": 1, "action": {"type": "allow"},
     "condition": {"urlFilter": "||example.com/ok", "resourceTypes": ["script"]}},
    {"id": 3, "priority": 1, "action": {"type": "redirect", "redirect": {"url": "x"}},
     "condition": {"urlFilter": "foo"}},  # 不支持，应跳过
]
json.dump(dnr, open(extdir + "/rules.json", "w"))

# 打包成 .zip 和 .crx3
def zipdir(src, dst):
    with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as z:
        for root, _, fs in os.walk(src):
            for f in fs:
                full = os.path.join(root, f)
                z.write(full, os.path.relpath(full, src))
zipdir(extdir, out + "/ext.zip")
# CRX3：Cr24, ver=3, headerLen, header(任意), 然后 zip
zipbytes = open(out + "/ext.zip", "rb").read()
header = b"\x00" * 40  # 假的头部，解析时按长度跳过
crx = b"Cr24" + struct.pack("<I", 3) + struct.pack("<I", len(header)) + header + zipbytes
open(out + "/ext.crx", "wb").write(crx)

# 过滤规则列表（EasyList 风格）
flt = """! Title: Test filter
! 注释行
||ads.example.com^$third-party
||track.net^$script,image
@@||example.com/allowed^
|http://only.start.com/
/banner/*
example.com,test.org##.ad-banner
##.generic-ad
~good.com##.maybe
example.com#@#.ad-banner
/regex.*only/
||cookie.example.com^$cookie
||case.com^$match-case,script
"""
open(out + "/easylist.txt", "w").write(flt)
print("generated", out)
