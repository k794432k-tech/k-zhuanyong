import json, subprocess, sys
BIN, DIR = sys.argv[1], sys.argv[2]
fails, passes = [], 0
def chk(name, cond, why=""):
    global passes
    if cond: passes += 1
    else: fails.append(f"{name}: {why}")

def run(args):
    r = subprocess.run([BIN]+args, capture_output=True, text=True, timeout=120)
    if r.returncode != 0: fails.append("checker exit "+r.stderr[-800:]); return []
    return [json.loads(l) for l in r.stdout.splitlines() if l.strip()]

# 扩展：crx 和 zip 应当解析一致
res = {d["file"]: d for d in run([DIR+"/ext.crx", DIR+"/ext.zip"])}
for f in ["ext.crx", "ext.zip"]:
    e = res.get(f, {})
    if "error" in e: fails.append(f+": "+e["error"]); continue
    chk(f+".name", e.get("name") == "测试扩展", e.get("name"))
    chk(f+".desc", e.get("description") == "一个测试用的扩展", e.get("description"))
    chk(f+".mv", e.get("manifestVersion") == 3, e.get("manifestVersion"))
    sc = e.get("scripts", [])
    chk(f+".scriptcount", len(sc) == 2, str(len(sc)))
    if len(sc) == 2:
        a, b = sc[0], sc[1]
        chk(f+".s1.matches", a["matches"] == ["*://*.example.com/*", "https://test.org/*"], str(a["matches"]))
        chk(f+".s1.exclude", a["excludeMatches"] == ["*://*.example.com/admin/*"], str(a["excludeMatches"]))
        chk(f+".s1.runAt", a["runAt"] == "document_end", a["runAt"])
        chk(f+".s1.allFrames", a["allFrames"] == True, str(a["allFrames"]))
        chk(f+".s1.code", "var LIB=1" in a["code"] and "console.log('main'" in a["code"], a["code"][:80])
        chk(f+".s1.order", a["code"].index("LIB=1") < a["code"].index("console.log('main'"), "js 顺序错")
        chk(f+".s1.css", ".ad{display:none" in a["css"], a["css"][:60])
        chk(f+".s2.matches", b["matches"] == ["<all_urls>"] and b["runAt"] == "document_start", str(b))
    chk(f+".files", "img/icon.png" in e.get("files", []) and "manifest.json" in e.get("files", []), str(e.get("files")))
    chk(f+".i18n", e.get("i18n", {}).get("extname") == "测试扩展", str(e.get("i18n")))
    chk(f+".warn.bg", any("background" in w or "后台" in w for w in e.get("warnings", [])), str(e.get("warnings")))
    chk(f+".warn.popup", any("popup" in w or "弹窗" in w for w in e.get("warnings", [])), str(e.get("warnings")))
    # DNR：block + allow 两条，redirect 跳过
    chk(f+".blockerCount", e.get("blockerCount") == 2, str(e.get("blockerCount")))
    try: bj = json.loads(e.get("blockerJSON") or "[]")
    except: bj = []
    chk(f+".blocker.block", any(r["action"]["type"]=="block" and "ads" in r["trigger"]["url-filter"]
        and set(r["trigger"].get("resource-type",[]))=={"script","image"} for r in bj), str(bj))
    chk(f+".blocker.allow", any(r["action"]["type"]=="ignore-previous-rules" for r in bj), str(bj))

# 过滤列表
fr = run(["--filter", DIR+"/easylist.txt"])
e = fr[0] if fr else {}
rules = json.loads(e.get("json","[]"))
def find(pred): return next((r for r in rules if pred(r)), None)
chk("flt.count", e.get("count") == 9, f"{e.get('count')} note={e.get('note')}")
chk("flt.skipped", e.get("skipped") == 3, str(e.get("skipped")))
r = find(lambda r: "ads" in r["trigger"]["url-filter"] and r["action"]["type"]=="block")
chk("flt.ads", r and r["trigger"].get("load-type")==["third-party"] and r["trigger"]["url-filter"].startswith("^[^:]+://+([^:/]+\\.)?ads\\.example\\.com"), str(r))
r = find(lambda r: "track" in r["trigger"]["url-filter"])
chk("flt.track", r and set(r["trigger"].get("resource-type",[]))=={"script","image"}, str(r))
chk("flt.allow", any(r["action"]["type"]=="ignore-previous-rules" for r in rules), "no allow")
r = find(lambda r: "only" in r["trigger"]["url-filter"])
chk("flt.start", r and r["trigger"]["url-filter"].startswith("^http://only\\.start\\.com/"), str(r))
r = find(lambda r: "banner" in r["trigger"]["url-filter"])
chk("flt.banner", r and r["trigger"]["url-filter"]=="/banner/.*", str(r))
r = find(lambda r: r["action"].get("selector")=="example.com,test.org" or (r["action"]["type"]=="css-display-none" and ".ad-banner" in r["action"].get("selector","")))
chk("flt.hide.domain", r and r["trigger"].get("if-domain")==["*example.com","*test.org"] and ".ad-banner" in r["action"]["selector"], str(r))
r = find(lambda r: r["action"].get("selector")==".generic-ad")
chk("flt.hide.generic", r and r["trigger"]["url-filter"]==".*" and "if-domain" not in r["trigger"], str(r))
r = find(lambda r: r["action"].get("selector")==".maybe")
chk("flt.hide.unless", r and r["trigger"].get("unless-domain")==["*good.com"], str(r))
r = find(lambda r: "case\\.com" in r["trigger"]["url-filter"])
chk("flt.matchcase", r and r["trigger"].get("url-filter-is-case-sensitive")==True and r["trigger"].get("resource-type")==["script"], str(r))

msg = f"扩展/拦截导入测试：通过 {passes}，失败 {len(fails)}"
print(msg)
for f in fails: print("FAIL", f)
print("::%s::%s" % ("notice" if not fails else "error", (msg+"\n"+"\n".join("FAIL "+f[:800] for f in fails)).replace("%","%25").replace("\r","").replace("\n","%0A")))
sys.exit(1 if fails else 0)
