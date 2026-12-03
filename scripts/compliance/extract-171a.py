#!/usr/bin/env python3
"""Reads NIST SP 800-171A (June 2018) and prints its assessment objectives as JSON.

The source is NIST's PDF, a work of the U.S. government (public domain):
  https://nvlpubs.nist.gov/nistpubs/SpecialPublications/NIST.SP.800-171A.pdf
  SHA-256 21bf3acc43f4284f723639b82eb71e3ce597fa3610f7e9dcf5e8484e22bc0f71

Usage: extract-171a.py NIST.SP.800-171A.pdf > objectives.json
The output is a list of {req_id, obj_id, text, methods}. It needs poppler's pdftotext. The result
goes into the objectives of the SP 800-171 r2 and CMMC Level 2 packs (ADR-0078, section 12).
"""
import hashlib
import json
import re
import subprocess
import sys

SHA256 = "21bf3acc43f4284f723639b82eb71e3ce597fa3610f7e9dcf5e8484e22bc0f71"
OBJ = re.compile(r"^(3\.\d+\.\d+)\[([a-z]+)\]\s*(.*)$")
REQ = re.compile(r"^(3\.\d+\.\d+)\s*SECURITY REQUIREMENT")
STOP = re.compile(r"^(POTENTIAL|ASSESSMENT|Examine|Interview|Test|SECURITY|Determine|This publication|NIST SP|CHAPTER|APPENDIX|[A-Z ]{12,}$)")


def main(path):
    raw = open(path, "rb").read()
    if hashlib.sha256(raw).hexdigest() != SHA256:
        sys.exit("extract-171a: the PDF is not the pinned one")
    text = subprocess.run(["pdftotext", "-raw", path, "-"], capture_output=True, check=True, text=True).stdout
    out, req, cur = [], None, None
    methods, seen = {}, set()
    for ln in text.splitlines():
        ln = ln.strip()
        m = REQ.match(ln)
        if m:
            req, cur = m.group(1), None
            continue
        m = OBJ.match(ln)
        if m:
            cur = {"req_id": m.group(1), "obj_id": m.group(2), "text": m.group(3)}
            # The publication shows requirement 3.1.3 twice (as the worked example of chapter 2); keep one.
            if (cur["req_id"], cur["obj_id"]) in seen:
                continue
            seen.add((cur["req_id"], cur["obj_id"]))
            out.append(cur)
            continue
        if cur is not None:
            if not ln or STOP.match(ln):
                cur = None
            else:
                cur["text"] += " " + ln
        mm = re.match(r"^(Examine|Interview|Test):", ln)
        if mm and req:
            methods.setdefault(req, [])
            if mm.group(1).lower() not in methods[req]:
                methods[req].append(mm.group(1).lower())
    for o in out:
        o["methods"] = methods.get(o["req_id"], ["examine", "interview", "test"])
        o["text"] = re.sub(r"\s+", " ", o["text"])
    json.dump(out, sys.stdout, indent=1)


if __name__ == "__main__":
    main(sys.argv[1])
