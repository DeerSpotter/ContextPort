#!/usr/bin/env python3
"""Loopback HTTPS streaming page for the iOS simulator regression test."""
import argparse
import json
import ssl
import threading
import html
import re
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

LINKS = r"""<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body style="font: 20px -apple-system; padding: 24px">
<p><a href="https://example.com/">Ordinary external link</a></p>
<p><a href="https://example.com/" target="_blank" rel="noopener">New window link</a></p>
<p><button onclick="setTimeout(function(){window.open('https://example.com/','_blank')},250)">Scripted external link</button></p>
<p id="taps">Links tapped: 0</p>
<script>
// State lives only in this document. A replacement or reload resets the count.
let taps = 0;
for (const control of document.querySelectorAll('a, button')) {
    control.addEventListener('click', () => {
        document.getElementById('taps').textContent = 'Links tapped: ' + (++taps);
    });
}
</script>
</body></html>"""

PAGE = r"""<!doctype html>
<html><head><meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{font:18px -apple-system;padding:24px}input,button{font:inherit;padding:12px;margin:8px 0}</style>
</head><body>
<p id="mode"></p><p id="secure"></p>
<form id="compose"><input aria-label="Message" id="prompt-textarea" autocomplete="off">
<button type="submit" aria-label="Send test message">Send test message</button></form>
<p id="sent"></p><div id="reply"></div><p id="status">Ready</p>
<script>
(()=>{
if(document.getElementById('mode'))document.getElementById('mode').textContent='Storage mode: '+new URL(location.href).searchParams.get('mode');
document.getElementById('secure').textContent=window.isSecureContext&&location.protocol==='https:'?'HTTPS secure context':'Insecure context';
if(location.pathname==='/profile'){
  const info=window.cpProfile;
  const secure=document.getElementById('secure');
  secure.textContent='WebKit store: '+(info.persistent?'persistent':'nonpersistent');
  const restore=document.createElement('p');
  restore.textContent='Primary session restore: '+(info.snapshot?'snapshot':'WebKit only');
  secure.after(restore);
}
const form=document.getElementById('compose'), input=document.getElementById('prompt-textarea');
const reply=document.getElementById('reply'), status=document.getElementById('status');
form.addEventListener('submit',async event=>{
  event.preventDefault();
  const prompt=input.value.trim();
  if(!prompt)return;
  form.querySelector('button').disabled=true;
  input.value='';
  input.blur();
  document.getElementById('sent').textContent='User sent: '+prompt;
  status.textContent='Waiting for network';
  try {
    const stalled = location.pathname.startsWith('/recovery/') && !document.getElementById('restored');
    const postPath=location.pathname;
    if (stalled) {
      // A new saved conversation acquires its URL before a reply arrives.
      history.pushState({}, '', '/c/'+postPath.split('/').pop());
      const sent=document.getElementById('sent');
      sent.setAttribute('data-message-id','sent-turn');
      sent.setAttribute('data-message-author-role','user');
    }
    const response=await fetch(stalled ? postPath : '/reply',{method:'POST',cache:'no-store',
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

# Simulate a same-document sidebar navigation that leaves a working
# composer but renders no messages at the new URL.
# A fresh GET renders the modern Work layout. No provider traffic is used.
ROUTE = r"""<!doctype html><html><head>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>button,input{font:18px sans-serif;padding:12px;margin:8px}</style></head>
<body>
<button id="drawer">Open chats</button>
<nav hidden><button id="chat">Saved conversation</button></nav>
<main><p id="state">Home</p><input id="prompt-textarea" aria-label="Message">
<div><button id="blur">Finish editing</button><button id="clear">Discard draft</button></div></main>
<script>
const nav=document.querySelector('nav');
const editor=document.getElementById('prompt-textarea');
document.getElementById('blur').onclick=()=>editor.blur();
document.getElementById('clear').onclick=()=>{editor.value='';editor.blur()};
document.getElementById('drawer').onclick=()=>{nav.hidden=!nav.hidden};
document.getElementById('chat').onclick=()=>{
  history.pushState({}, '', '/c/'+location.pathname.split('/').pop());
  nav.hidden=true;
  document.getElementById('state').textContent='Conversation pending';
};
</script></body></html>"""

# A chat footer outside main/form, like the Work interface. The first POST
# succeeds but leaves the footer at keyboard height. The first saved GET
# has the accepted prompt only. The next one contains its finished reply.
# Row keys are intentionally local to the document.
VIEWPORT = r"""<!doctype html><html><head>
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
body{font:17px sans-serif;margin:12px}button,textarea{font:inherit;padding:10px}
footer{display:flex;position:fixed;inset:auto 0 0;align-items:center;gap:6px;padding:10px}
footer.held{bottom:44vh} [data-composer-input]{flex:1;min-width:0}
textarea{box-sizing:border-box;width:100%;resize:none}
</style></head><body>
<button id="menu">Open menu</button>
<main data-turn-key="live-row"></main>
<p id="status">Ready</p>
<footer data-thread-scroll-footer="true">
<div data-composer-input><textarea rows="1" aria-label="Message"></textarea></div>
<button id="send">Send</button>
</footer>
<script>
const field=document.querySelector('textarea'), button=document.querySelector('#send');
const statusLine=document.querySelector('#status'), thread=document.querySelector('main');
const menu=document.querySelector('#menu');
menu.onclick=()=>{menu.textContent=menu.textContent==='Open menu'?'Close menu':'Open menu'};
button.onclick=async()=>{
  const text=field.value.trim();
  if(!text)return;
  field.value='';
  field.blur();
  const first=location.pathname.startsWith('/viewport/');
  const key=location.pathname.split('/').pop();
  button.disabled=true;
  try {
    const response=await fetch(first?'/recovery/'+key:'/reply',{method:'POST',cache:'no-store',
      headers:{'Content-Type':'application/json'},body:JSON.stringify({prompt:text})});
    if(!response.ok)throw new Error('HTTP '+response.status);
    if(first){
      const reader=response.body.getReader();
      const chunk=await reader.read();
      if(chunk.done)throw new Error('Missing acknowledgement');
      history.pushState({},'', '/c/'+key);
      const sent=document.createElement('p');
      sent.setAttribute('data-accepted-prompt-id','accepted-1');
      sent.textContent=text;
      thread.append(sent);
      document.querySelector('footer').className='held';
      button.setAttribute('aria-label','Stop response');
      statusLine.textContent='Accepted, reply pending';
      return;
    }
    const data=await response.text();
    const items=data.trim().split('\n\n').map(raw=>JSON.parse(raw.slice(6)));
    if(items[0].text!=='Network echo: '+text||items[1].text!=='Network second chunk.'||!items[2].done)
      throw new Error('Incomplete stream');
    statusLine.textContent='Reply received for '+text;
    button.disabled=false;
  } catch(error) {statusLine.textContent='Failed: '+error.message;}
};
</script></body></html>"""


def viewport_page(state):
    prompt = '<p data-accepted-prompt-id="accepted-1">' + html.escape(state["prompt"]) + '</p>'
    if state["reads"] > 1:
        prompt += ('<div data-chatgpt-assistant-response data-final-response>Saved response visible</div>'
                   f'<p>Original POST count: {state["posts"]}</p>'
                   f'<p>Refresh GET count: {state["reads"]}</p>')
    return VIEWPORT.replace('<main data-turn-key="live-row"></main>',
                            '<main data-turn-key="saved-row">' + prompt + '</main>')


# The first reply module fails after the server has accepted a real POST.
# The visible chat keeps its working composer and Stop control. A separate
# script GET must succeed before the saved document can render the answer.
MODULE_PAGE = r"""<!doctype html><html><head>
<meta name="viewport" content="width=device-width,initial-scale=1">
<link rel="modulepreload" href="/cdn/assets/RUN/menu.mjs">
<style>body{font:18px sans-serif}button,input{font:inherit;padding:12px;margin:6px}</style>
</head><body>
<button id="menu">Open menu</button><main id="messages"></main>
<p id="status">Ready</p><input id="prompt-textarea" aria-label="Message">
<button id="send">Send</button>
<script>
const menu=document.getElementById('menu');
menu.onclick=()=>{menu.textContent=menu.textContent==='Open menu'?'Close menu':'Open menu'};
const editor=document.querySelector('input'), button=document.getElementById('send');
button.onclick=async()=>{
  const prompt=editor.value;
  editor.value='';editor.blur();button.disabled=true;
  const response=await fetch('/recovery/RUN',{method:'POST',body:JSON.stringify({prompt})});
  const reader=response.body.getReader();
  if((await reader.read()).done) throw new Error('No acknowledgement');
  history.pushState({},'', '/c/RUN');
  const question=document.createElement('p');
  question.dataset.acceptedPromptId='module-turn';question.textContent=prompt;
  document.querySelector('main').append(question);
  button.setAttribute('aria-label','Stop response');
  const script=document.createElement('script');
  script.type='module';script.src='/cdn/assets/RUN/reply.js';
  script.onerror=()=>{document.getElementById('status').textContent='Reply script unavailable'};
  document.head.append(script);
};
</script></body></html>"""


def module_page(key, state):
    ready = state.get('requests', 0) >= 2 and key in preloaded
    question = '<p data-accepted-prompt-id="module-turn">Load modules</p>'
    counts = f'<p>Original POST count: {state["posts"]}</p><p>Refresh GET count: {state["reads"]}</p>'
    reply = ('<p id="reply" data-turn-response="answer"></p>'
             f'<script type="module" src="/cdn/assets/{key}/reply.js"></script>') if ready else ''
    return MODULE_PAGE.replace('RUN', key).replace('<main id="messages"></main>',
        '<main id="messages">' + question + reply + counts + '</main>')


preloaded = set()


def saved_page():
    restored = ('<section data-turn-key="a-turn"><p data-user-message-bubble>Earlier question</p>'
                '<p data-turn-response="answer">Saved answer rendered</p></section>'
                '<button id="menu" onclick="this.textContent=this.textContent===&quot;Open menu&quot;?'
                '&quot;Close menu&quot;:&quot;Open menu&quot;">Open menu</button>')
    return PAGE.replace('<p id="mode"></p>', restored)

# Each UI test gets a unique path. Simulate a server that accepted exactly
# one message but lost the live reply stream. Only a subsequent GET can
# restore the completed turn. No test sends a real provider message.
recovery_lock = threading.Lock()
sessions = {}


def recovery_page(path, *, saved_route=False):
    with recovery_lock:
        state = sessions.get(path)
        if not state:
            return 200, saved_page() if saved_route else PAGE
        state["reads"] += 1
        if state["prompt"] == "Load modules":
            return 200, module_page(path.rsplit("/", 1)[-1], state)
        state = state.copy()
    if state["prompt"] == "Test":
        # Keep the first saved chat provisional longer than two JavaScript
        # deadlines. On commit it still contains only the pending message.
        if state["reads"] == 1:
            time.sleep(6)
        return 200, viewport_page(state)
    if state["reads"] == 1:
        # A hidden textarea fooled the old "composer or message" check.
        return 200, "<!doctype html><body><textarea hidden></textarea></body>"
    if state["prompt"] == "Fail refresh":
        return 503, "Fixture unavailable"
    turn_id = "older-turn" if state["prompt"] == "Stale reply" else "sent-turn"
    saved = (
        f'<p data-message-id="{turn_id}" data-message-author-role="user">Earlier message</p>'
        '<div id="restored" data-message-author-role="assistant">'
        f'<p>Restored reply: {html.escape(state["prompt"])}</p>'
        f'<p>Original POST count: {state["posts"]}</p>'
        f'<p>Refresh GET count: {state["reads"]}</p></div>'
    )
    return 200, PAGE.replace('<p id="sent">', saved + '<p id="sent">')


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 15

    def send_bytes(self, status, content_type, data):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urlsplit(self.path).path
        module = re.fullmatch(r"/cdn/assets/([A-F0-9-]{36})/(menu[.]mjs|reply[.]js)", path)
        if module:
            key, name = module.groups()
            with recovery_lock:
                if name == "menu.mjs":
                    preloaded.add(key)
                    status, data = 200, b"export const name = 'menu';"
                else:
                    state = sessions["/recovery/" + key]
                    state["requests"] = state.get("requests", 0) + 1
                    if state["requests"] == 1:
                        status, data = 503, b"Unavailable"
                    else:
                        status, data = 200, b"document.getElementById('reply').textContent='Saved module reply';"
            self.send_bytes(status, "text/javascript", data)
        elif re.fullmatch(r"/modules/[A-F0-9-]{36}", path):
            page = MODULE_PAGE.replace("RUN", path.rsplit("/", 1)[-1])
            self.send_bytes(200, "text/html; charset=utf-8", page.encode())
        elif path == "/links":
            self.send_bytes(200, "text/html; charset=utf-8", LINKS.encode())
        elif re.fullmatch(r"/viewport/[A-F0-9-]{36}", path):
            self.send_bytes(200, "text/html; charset=utf-8", VIEWPORT.encode())
        elif re.fullmatch(r"/route/[A-F0-9-]{36}", path):
            self.send_bytes(200, "text/html; charset=utf-8", ROUTE.encode())
        elif re.fullmatch(r"/c/[A-F0-9-]{36}", path):
            status, page = recovery_page("/recovery/" + path.rsplit("/", 1)[-1], saved_route=True)
            self.send_bytes(status, "text/html; charset=utf-8", page.encode())
        elif re.fullmatch(r"/recovery/[A-F0-9-]{36}", path):
            status, page = recovery_page(path)
            self.send_bytes(status, "text/html; charset=utf-8", page.encode())
        elif path in ("/", "/profile"):
            self.send_bytes(200, "text/html; charset=utf-8", PAGE.encode())
        elif path == "/health":
            self.send_bytes(200, "text/plain", b"ready")
        else:
            self.send_bytes(404, "text/plain", b"Not found")

    def do_POST(self):
        recovery = re.fullmatch(r"/recovery/[A-F0-9-]{36}", self.path)
        if not recovery and self.path != "/reply":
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
        if recovery:
            with recovery_lock:
                state = sessions.setdefault(self.path, {"posts": 0, "reads": 0, "prompt": prompt})
                state["posts"] += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        try:
            if recovery:
                pending = b'data: {"text":"Message accepted, waiting for reply"}\n\n'
                self.wfile.write(("%X\r\n" % len(pending)).encode() + pending + b"\r\n")
                self.wfile.flush()
                time.sleep(60)
                self.close_connection = True
                return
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
    # Perform TLS on the worker's first read. A speculative connection
    # without a ClientHello must not block the listener for every other tab.
    server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    print("HTTPS fixture listening on 127.0.0.1:18765", flush=True)
    server.serve_forever()

if __name__ == "__main__":
    main()
