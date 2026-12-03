from lib import *

IP = "https://127.0.0.1:19443"
c = Console(IP)
tok = open(f"{D}/run/data/setup-token").read().strip()
c.call("POST", "/setup", {"token": tok, "organizationName": "Proof Org", "displayName": "Proof Admin", "email": EMAIL, "password": PASSWORD})
_, v = c.call("POST", "/auth/login", {"email": EMAIL, "password": PASSWORD})
c.csrf = v["csrfToken"]
print("state after login:", v["state"])
_, enr = c.call("POST", "/auth/mfa/totp/begin", {"password": PASSWORD})
secret = enr["secret"]
_, res = c.call("POST", "/auth/mfa/totp/confirm", {"code": c.code(secret)})
c.csrf = res["session"]["csrfToken"]
st = load()
st["secret"] = secret
save(st)
code, sites = c.call("GET", "/sites")
print("sites:", json.dumps(sites)[:300])
