#!/usr/bin/env python3
"""Check DSH login without printing the startup token or putting it in argv."""

import http.client
import os
import re
import stat
from pathlib import Path

log = Path("/run/lavasec-dsh/web.log")
for path in (log.parent, log):
    info = path.stat()
    assert info.st_uid == os.getuid() and not stat.S_IMODE(info.st_mode) & 0o077

link = re.search(r"^dsh web: http://127\.0\.0\.1:3080(/\?token=\S+)$", log.read_text(), re.M)
assert link, "no loopback login link"
conn = http.client.HTTPConnection("127.0.0.1", 3080, timeout=10)


def get(path, headers=None):
    conn.request("GET", path, headers=headers or {})
    response = conn.getresponse()
    response.read()
    return response


assert get("/api/remote.mux").status == 401
assert get("/?token=invalid").status == 401
login = get(link[1])
assert login.status == 303
cookie = login.getheader("Set-Cookie").split(";", 1)[0]
page = get("/", {"Cookie": cookie})
assert page.status == 200 and page.getheader("Content-Type").startswith("text/html")
print("DSH denied anonymous access and accepted the private sign-in link")
