import os, base64, hashlib, hmac, json, struct, sys, time
import requests
import urllib3

urllib3.disable_warnings()
D = os.environ.get("PROOF_DIR") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "work")
EMAIL = "admin@proof.test"
PASSWORD = "Proof-passw0rd-long-enough-1"
STATE = f"{D}/state.json"


def load():
    try:
        return json.load(open(STATE))
    except FileNotFoundError:
        return {}


def save(s):
    cur = load().get("last_step", 0)
    s["last_step"] = max(cur, s.get("last_step", 0))
    json.dump(s, open(STATE, "w"), indent=1)


def totp(secret, step=0):
    key = base64.b32decode(secret.replace(" ", "").upper() + "=" * (-len(secret) % 8))
    counter = int(time.time() // 30) + step
    mac = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
    o = mac[-1] & 0xF
    return str((struct.unpack(">I", mac[o:o + 4])[0] & 0x7FFFFFFF) % 1000000).zfill(6)


class Console:
    """The console API as the web console uses it, over one host name."""

    def __init__(self, base):
        self.base = base.rstrip("/")
        self.s = requests.Session()
        self.s.verify = False
        self.csrf = ""
        self.used_step = {}

    def call(self, method, path, body=None, ok=(200, 201, 202, 204), allow=()):
        h = {"Origin": self.base}
        if method != "GET" and self.csrf:
            h["X-CSRF-Token"] = self.csrf
        r = self.s.request(method, self.base + "/api/v1" + path, json=body, headers=h, timeout=60)
        if r.status_code not in ok and r.status_code not in allow:
            raise SystemExit(f"{method} {path} -> {r.status_code} {r.text[:400]}")
        try:
            return r.status_code, (r.json() if r.content else None)
        except ValueError:
            return r.status_code, r.text

    def login(self, secret):
        _, v = self.call("POST", "/auth/login", {"email": EMAIL, "password": PASSWORD})
        self.csrf = v.get("csrfToken", "")
        if v["state"] == "mfa_required":
            _, v = self.call("POST", "/auth/mfa/verify", {"code": self.code(secret)})
            self.csrf = v.get("csrfToken", self.csrf)
        _, v = self.call("GET", "/auth/session")
        self.csrf = v["csrfToken"]
        assert v["state"] == "active", v["state"]
        return v

    def code(self, secret):
        # The server never accepts a time step twice (nor an earlier one): use strictly increasing steps within
        # one step either side of now, waiting for the clock when they run out.
        while True:
            st = load()
            now = int(time.time() // 30)
            nxt = max(st.get("last_step", 0) + 1, now)
            if nxt <= now:
                st["last_step"] = nxt
                save(st)
                return totp(secret, nxt - now)
            time.sleep(5)

    def stepup(self, secret):
        self.call("POST", "/auth/step-up/totp", {"code": self.code(secret)})
