"""Serves index.html and hands the page a LiveKit token, so the API secret stays on the server."""

import json
import os
import secrets
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from dotenv import load_dotenv
from livekit import api

load_dotenv()
PAGE = Path(__file__).with_name("index.html")
PORT = int(os.environ.get("PORT", "8000"))


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/token":
            # a new room each time, so the agent worker is dispatched to it
            room = "stork-live-" + secrets.token_hex(4)
            token = (
                api.AccessToken(
                    os.environ["LIVEKIT_API_KEY"], os.environ["LIVEKIT_API_SECRET"]
                )
                .with_identity("user-" + secrets.token_hex(4))
                .with_grants(api.VideoGrants(room_join=True, room=room))
                .to_jwt()
            )
            self._send(
                200,
                "application/json",
                json.dumps({"url": os.environ["LIVEKIT_URL"], "token": token}).encode(),
            )
        elif path in ("/", "/index.html"):
            self._send(200, "text/html; charset=utf-8", PAGE.read_bytes())
        else:
            self._send(404, "text/plain", b"not found")

    def _send(self, status, content_type, body):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    print(f"Open http://localhost:{PORT}")
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
