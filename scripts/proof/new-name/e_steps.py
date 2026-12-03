from probe import *

IP = "https://127.0.0.1:19443"
NAME = "https://rmm.easyrmm.test:19443"
MESH = "https://mesh.rmm.easyrmm.test:19443"
st = load()
which = sys.argv[1]
host = NAME if which in ("redirect", "remove") else IP
c = Console(host)
c.login(st["secret"])


def status():
    _, s = c.call("GET", "/settings/names")
    return s


def show(label):
    s = status()
    print(f"[{label}] primary {s['primary']['console']}; devices {s['devices']}; remote {s['remote']['state']}; "
          f"redirect {s['redirect']['state']} {s['redirect']['blockers']}; removal {s['removal']['state']} {s['removal']['reasons']}; "
          f"start-gate {s['start']['blockers']}; env {s['env']['state']}")


if which == "start":
    show("before step 1")
    c.stepup(st["secret"])
    print("step 1:", c.call("POST", "/settings/names/move", {"console": NAME, "mesh": MESH})[1]["to"])
    show("step 1 taken")
    contact("step 1", expect_origin="https://rmm.easyrmm.test", wait=120)
elif which == "remote":
    c.stepup(st["secret"])
    print("step 2:", c.call("POST", "/settings/names/remote", {"confirm": True})[0])
    show("step 2 taken")
    contact("step 2", expect_origin="https://rmm.easyrmm.test", wait=60)
elif which == "redirect":
    c.stepup(st["secret"])
    code, r = c.call("POST", "/settings/names/redirect", {"anyway": False}, allow=(409,))
    print("step 4:", code, json.dumps(r)[:300])
    if code == 409:
        c.stepup(st["secret"])
        print("step 4 anyway:", c.call("POST", "/settings/names/redirect", {"anyway": True})[0])
    show("step 4 taken")
    contact("step 4", expect_origin="https://rmm.easyrmm.test", wait=60)
elif which == "remove":
    c.stepup(st["secret"])
    code, r = c.call("POST", "/settings/names/remove", {"anyway": False}, allow=(409,))
    print("step 5:", code, json.dumps(r)[:400])
    if code == 409:
        c.stepup(st["secret"])
        print("step 5 anyway:", c.call("POST", "/settings/names/remove", {"anyway": True})[0])
    show("step 5 taken")
    contact("step 5", expect_origin="https://rmm.easyrmm.test", wait=60)
elif which == "show":
    show("now")
