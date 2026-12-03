from probe import *
c = Console("https://127.0.0.1:19443")
c.login(load()["secret"])
_, s = c.call("GET", "/settings/certificates/added-name")
print(json.dumps(s["pair"])[:900])
