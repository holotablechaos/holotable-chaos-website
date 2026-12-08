"""Serve a folder the way GitHub Pages does: /dir -> 301 /dir/, /page -> page.html. Local only (127.0.0.1)."""
import http.server, os, sys
from functools import partial
class Handler(http.server.SimpleHTTPRequestHandler):
    def send_head(self):
        path = self.translate_path(self.path)
        if not os.path.exists(path) and not self.path.split("?")[0].split("#")[0].endswith("/") and os.path.isfile(path + ".html"):
            q = self.path.split("?", 1)
            self.path = q[0] + ".html" + ("?" + q[1] if len(q) > 1 else "")
        return super().send_head()
    def log_message(self, *a): pass
port, root = int(sys.argv[1]), sys.argv[2]
http.server.ThreadingHTTPServer(("127.0.0.1", port), partial(Handler, directory=root)).serve_forever()
