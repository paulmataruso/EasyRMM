from lib import *

c = Console("https://127.0.0.1:19443")
st = load()
c.login(st["secret"])
_, orgs = c.call("GET", "/organizations")
org = orgs["items"][0]["id"]
_, site = c.call("POST", f"/organizations/{org}/sites", {"name": "Proof Site"})
site_id = site["id"]
_, nt = c.call("POST", f"/sites/{site_id}/enrollment-tokens", {"name": "proof", "deviceGroupId": None, "expiresInDays": 1, "maxUses": 5})
print(json.dumps({k: (v if k != "secret" else v[:8] + "...") for k, v in nt.items() if k != "token"}))
st.update(org=org, site=site_id, secret_token=nt["secret"])
save(st)
