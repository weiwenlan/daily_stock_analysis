#!/usr/bin/env python3
"""Exit 0 if the pre-market email for this close already went out, 1 if not.

Shared dedupe for the two runners (GitHub Actions and the Windows PC): both
check the sender's Gmail "Sent" folder for the subject, then send only on a miss.
Errors exit 2 so callers can choose to send anyway (a duplicate beats no email).

Usage: already_sent.py <payload.json> <path/to/automation-email>
"""
import json
import sys
import urllib.parse
import urllib.request
from pathlib import Path

payload = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
sys.path.insert(0, str(Path(sys.argv[2]).resolve()))

try:
    import send  # automation-email/send.py: owns the OAuth credentials

    close = payload["closeDate"]
    # Subject is "[From Copilot] 美股盘前分析 · 基于 <close> 收盘" (automation-email src/render.tsx).
    query = f'in:sent subject:美股盘前分析 subject:"基于 {close} 收盘" newer_than:7d'
    url = "https://gmail.googleapis.com/gmail/v1/users/me/messages?" + urllib.parse.urlencode({"q": query, "maxResults": 1})
    request = urllib.request.Request(url, headers={"Authorization": "Bearer " + send.access_token()})
    with urllib.request.urlopen(request, timeout=30) as response:
        found = json.load(response).get("resultSizeEstimate", 0) > 0
except Exception as exc:  # noqa: BLE001 - any failure means "unknown"
    print(f"already_sent: check failed ({type(exc).__name__}); treating as not sent", file=sys.stderr)
    sys.exit(2)

print(f"already sent for {close}" if found else f"not sent yet for {close}")
sys.exit(0 if found else 1)
