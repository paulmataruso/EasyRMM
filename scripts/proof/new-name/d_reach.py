from probe import *

NAME = "https://rmm.easyrmm.test:19443"
st = load()
# A browser signs in through the new name (it needs routing, a certificate and the CSRF origin check) and confirms it.
n = Console(NAME)
v = n.login(st["secret"])
print("signed in at the new name:", v["user"]["email"])
print("browser-confirm:", n.call("POST", "/settings/certificates/added-name/browser-confirm", {})[0])
c = Console("https://127.0.0.1:19443")
c.login(st["secret"])
for i in range(80):
    _, s = c.call("GET", "/settings/certificates/added-name")
    p = s["pair"]
    print(i, p["state"], "held", p["held"], "reachable", p["reachable"])
    if p["state"] == "trusted":
        break
    time.sleep(3)
# What the TLS certificate at the new name is: it must verify against Pebble's root, as the agent will check it.
import subprocess as sp
out = sp.run(["openssl", "s_client", "-connect", "127.0.0.1:19443", "-servername", "rmm.easyrmm.test", "-verify_hostname", "rmm.easyrmm.test",
              "-CAfile", f"{D}/pebble-root.pem", "-verify_return_error"], input="", capture_output=True, text=True, timeout=20)
print("TLS at the name:", [l for l in out.stdout.splitlines() if "Verify return code" in l or "Verification" in l][:2])
contact("after adding the name", wait=60)
