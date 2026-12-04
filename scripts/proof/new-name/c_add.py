from probe import *

IP = "https://127.0.0.1:19443"
NAME = "https://rmm.easyrmm.test:19443"
c = Console(IP)
st = load()
c.login(st["secret"])
_, pre = c.call("POST", "/settings/certificates/added-name/check", {"console": "rmm.easyrmm.test", "mesh": "mesh.rmm.easyrmm.test"})
print("preflight:", json.dumps(pre)[:400])
c.stepup(st["secret"])
print(c.call("POST", "/settings/certificates/added-name", {"console": "rmm.easyrmm.test", "mesh": "mesh.rmm.easyrmm.test"}))
for i in range(40):
    _, s = c.call("GET", "/settings/certificates/added-name")
    p = s.get("pair") or {}
    print(i, p.get("state"), p.get("held"), "reachable", p.get("reachable"), "agents", p.get("agentsAsked"), p.get("agentsPassed"))
    if p.get("held") and all(p["held"].values()):
        break
    time.sleep(3)
