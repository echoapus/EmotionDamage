"""Allowlist HTTPS proxy for the sandbox.

serve:   runs outside the sandbox, listens on .agent-state/proxy.sock, allows CONNECT
         only to LLM hosts in ALLOW, logs every decision to .agent-state/proxy.log.
forward: runs inside the sandbox (no network), relays 127.0.0.1:8888 to /tmp/llm-proxy.sock.
"""
import asyncio, os, sys, time

ALLOW = (".googleapis.com", ".google.com", ".openai.com", ".chatgpt.com")  # Gemini/Google OAuth, OpenAI/ChatGPT login
HERE = os.path.dirname(os.path.abspath(__file__))
STATE = os.path.join(os.path.dirname(HERE), ".agent-state")


def allowed(host: str) -> bool:
    host = host.lower().rstrip(".")
    return any(host == s[1:] or host.endswith(s) for s in ALLOW)


async def pipe(r, w):
    try:
        while data := await r.read(65536):
            w.write(data)
            await w.drain()
    except (ConnectionError, asyncio.CancelledError):
        pass
    finally:
        w.close()


def log(line):
    with open(os.path.join(STATE, "proxy.log"), "a") as f:
        f.write(f"{time.strftime('%H:%M:%S')} {line}\n")


async def handle(r, w):
    head = await r.readuntil(b"\r\n\r\n")
    method, target, _ = head.split(b"\r\n", 1)[0].decode().split(" ", 2)
    host, _, port = target.rpartition(":")
    if method != "CONNECT" or port != "443" or not allowed(host):
        log(f"DENY {method} {target}")
        w.write(b"HTTP/1.1 403 Forbidden\r\n\r\n")
        await w.drain()
        w.close()
        return
    log(f"ALLOW {target}")
    ur, uw = await asyncio.open_connection(host, 443)
    w.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
    await w.drain()
    await asyncio.gather(pipe(r, uw), pipe(ur, w))


async def forward(r, w):
    ur, uw = await asyncio.open_unix_connection("/tmp/llm-proxy.sock")
    await asyncio.gather(pipe(r, uw), pipe(ur, w))


async def main(mode):
    if mode == "serve":
        os.makedirs(STATE, exist_ok=True)
        sock = os.path.join(STATE, "proxy.sock")
        if os.path.exists(sock):
            os.unlink(sock)
        server = await asyncio.start_unix_server(handle, sock)
    else:
        server = await asyncio.start_server(forward, "127.0.0.1", 8888)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    assert allowed("generativelanguage.googleapis.com") and allowed("oauth2.googleapis.com")
    assert not allowed("github.com") and not allowed("evilgoogle.com") and not allowed("google.com.evil.io")
    asyncio.run(main(sys.argv[1]))
