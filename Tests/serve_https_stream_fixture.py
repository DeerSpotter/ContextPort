#!/usr/bin/env python3
"""Loopback HTTPS streaming page for the iOS simulator regression test."""
import argparse
import json
import ssl
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

LINKS = r"""<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body style="font: 20px -apple-system; padding: 24px">
<p><a href="https://example.com/">Ordinary external link</a></p>
<p><a href="https://example.com/" target="_blank" rel="noopener">New window link</a></p>
<p><button onclick="setTimeout(function(){window.open('https://example.com/','_blank')},250)">Scripted external link</button></p>
</body></html>"""

PAGE = r"""<!doctype html>
<html><head><meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{font:18px -apple-system;padding:24px}input,button{font:inherit;padding:12px;margin:8px 0}</style>
</head><body>
<p id="mode"></p><p id="secure"></p>
<form id="compose"><input aria-label="Message" id="message" autocomplete="off">
<button type="submit" aria-label="Send test message">Send test message</button></form>
<p id="sent"></p><div id="reply"></div><p id="status">Ready</p>
<script>
(()=>{
document.getElementById('mode').textContent='Storage mode: '+new URL(location.href).searchParams.get('mode');
document.getElementById('secure').textContent=window.isSecureContext&&location.protocol==='https:'?'HTTPS secure context':'Insecure context';
if(location.pathname==='/profile'){
  const info=window.cpProfile;
  const secure=document.getElementById('secure');
  secure.textContent='WebKit store: '+(info.persistent?'persistent':'nonpersistent');
  const restore=document.createElement('p');
  restore.textContent='Primary session restore: '+(info.snapshot?'snapshot':'WebKit only');
  secure.after(restore);
}
const form=document.getElementById('compose'), input=document.getElementById('message');
const reply=document.getElementById('reply'), status=document.getElementById('status');
form.addEventListener('submit',async event=>{
  event.preventDefault();
  const prompt=input.value.trim();
  if(!prompt)return;
  form.querySelector('button').disabled=true;
  document.getElementById('sent').textContent='User sent: '+prompt;
  status.textContent='Waiting for network';
  try {
    const response=await fetch('/reply',{method:'POST',cache:'no-store',
      headers:{'Content-Type':'application/json'},body:JSON.stringify({prompt})});
    if(!response.ok||!response.body)throw new Error('HTTP '+response.status);
    const reader=response.body.getReader(), decoder=new TextDecoder();
    let buffer='';
    while(true){
      const chunk=await reader.read();
      if(chunk.done)break;
      buffer+=decoder.decode(chunk.value,{stream:true});
      const events=buffer.split('\n\n');buffer=events.pop();
      for(const event of events){
        if(!event.startsWith('data: '))continue;
        const item=JSON.parse(event.slice(6));
        if(item.done){status.textContent='Network reply complete';continue;}
        const line=document.createElement('p');line.textContent=item.text;reply.appendChild(line);
      }
    }
    if(status.textContent!=='Network reply complete')throw new Error('Incomplete stream');
  } catch(error) {status.textContent='Network reply failed: '+error.message;}
  finally {form.querySelector('button').disabled=false;}
});
})();
</script></body></html>"""

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def send_bytes(self, status, content_type, data):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/links":
            self.send_bytes(200, "text/html; charset=utf-8", LINKS.encode())
        elif path in ("/", "/profile"):
            self.send_bytes(200, "text/html; charset=utf-8", PAGE.encode())
        elif path == "/health":
            self.send_bytes(200, "text/plain", b"ready")
        else:
            self.send_bytes(404, "text/plain", b"Not found")

    def do_POST(self):
        if self.path != "/reply":
            self.send_bytes(404, "text/plain", b"Not found")
            return
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 4096:
                raise ValueError()
            prompt = json.loads(self.rfile.read(size))["prompt"]
            if not isinstance(prompt, str) or not 0 < len(prompt) <= 256:
                raise ValueError()
        except (ValueError, KeyError, TypeError):
            self.send_bytes(400, "text/plain", b"Invalid request")
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        try:
            for item in ({"text": "Network echo: " + prompt},
                         {"text": "Network second chunk."}, {"done": True}):
                data = ("data: " + json.dumps(item) + "\n\n").encode()
                self.wfile.write(("%X\r\n" % len(data)).encode() + data + b"\r\n")
                self.wfile.flush()
                time.sleep(0.6)
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
            self.close_connection = True

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", 18765), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(args.cert, args.key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    print("HTTPS fixture listening on 127.0.0.1:18765", flush=True)
    server.serve_forever()

if __name__ == "__main__":
    main()
