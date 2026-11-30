"""Run against a matching OpenResty binary and dynamic module."""
import argparse
import os
from pathlib import Path
import signal
import socket
import subprocess
import tempfile
import time
import urllib.request

parser = argparse.ArgumentParser()
parser.add_argument("module", type=Path)
parser.add_argument("--nginx", default="openresty")
parser.add_argument("--http-version", choices=("1.1", "2", "3"), default="1.1")
args = parser.parse_args()
env = os.environ.copy()
env.pop("RESTY_CURL_TEST_VERSION", None)
if args.http_version != "1.1":
    env["RESTY_CURL_TEST_VERSION"] = args.http_version
root = Path(__file__).resolve().parents[1]

with tempfile.TemporaryDirectory() as directory:
    prefix = Path(directory)
    (prefix / "logs").mkdir()
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1,IP:127.0.0.2,DNS:localhost",
        "-keyout", "key.pem", "-out", "cert.pem",
    ], cwd=prefix, check=True, stderr=subprocess.DEVNULL)
    with socket.socket() as a, socket.socket() as b, socket.socket() as c:
        for sock in (a, b, c):
            sock.bind(("127.0.0.1", 0))
        port, tls_port, origin_port = (sock.getsockname()[1] for sock in (a, b, c))

    origin_listen = ""
    mtls_listen = ""
    if args.http_version != "1.1":
        transport = "quic" if args.http_version == "3" else "ssl"
        origin_listen = f"""
            listen 127.0.0.2:{origin_port} {transport};
            ssl_protocols TLSv1.3;
            ssl_certificate "{prefix}/cert.pem";
            ssl_certificate_key "{prefix}/key.pem";"""
        if args.http_version == "2":
            origin_listen += "\nhttp2 on;"
            mtls_listen = "http2 on;"
        else:
            mtls_listen = f"listen 127.0.0.1:{tls_port} quic; ssl_protocols TLSv1.3;"

    config = '''
load_module "MODULE";
env RESTY_CURL_TEST_VERSION;
daemon off;
master_process off;
worker_shutdown_timeout 1s;
error_log stderr notice;
events { worker_connections 256; }
http {
    lua_ssl_trusted_certificate "PREFIX/cert.pem";
    lua_package_path "ROOT/tests/lib/?.lua;ROOT/lib/?.lua;;";
    add_header X-Test-Origin-Protocol $server_protocol always;
    keepalive_timeout 3s;
    lingering_timeout 200ms;
    lingering_time 1s;
    server {
        listen 127.0.0.1:TLS_PORT ssl;
        MTLS_LISTEN
        ssl_certificate "PREFIX/cert.pem";
        ssl_certificate_key "PREFIX/key.pem";
        ssl_client_certificate "PREFIX/cert.pem";
        ssl_verify_client on;
        location = /secure { return 200 $ssl_client_verify; }
    }
    server {
        listen 127.0.0.1:PORT;
        ORIGIN_LISTEN
        set $matrix_client_port ORIGIN_PORT;
        set $matrix_ca "PREFIX/cert.pem";
        set $tls_port TLS_PORT;
        location = /check { content_by_lua_file "ROOT/tests/check.lua"; }
        location = /barrier {
            content_by_lua_block {
                local s = package.loaded.barrier
                if not s then
                    s = assert(require("ngx.semaphore").new())
                    package.loaded.barrier = s
                    assert(s:wait(2))
                else
                    package.loaded.barrier = nil
                    s:post()
                end
                ngx.print(ngx.var.arg_id)
            }
        }
        location = /echo {
            content_by_lua_block {
                ngx.req.read_body()
                ngx.header["X-Repeat"] = {"alpha", "beta"}
                ngx.print(ngx.var.http_x_test, ":", ngx.req.get_uri_args().q,
                          ":", ngx.req.get_body_data())
            }
        }
        location = /large { content_by_lua_block { ngx.print(string.rep("x", 8388609)) } }
        location = /cancel {
            lua_check_client_abort on;
            content_by_lua_block {
                ngx.ctx.pending = true
                local cancelled = package.loaded.cancelled
                local function aborted()
                    if ngx.ctx.pending then
                        ngx.ctx.pending = false
                        cancelled:post()
                    end
                end
                assert(ngx.on_abort(aborted))
                package.loaded.started:post()
                for _ = 1, 100 do
                    ngx.print("pending")
                    if not ngx.flush(true) then return aborted() end
                    ngx.sleep(0.02)
                end
                ngx.ctx.pending = false
            }
            log_by_lua_block {
                if ngx.ctx.pending then package.loaded.cancelled:post() end
            }
        }
        location = /slow { content_by_lua_block { ngx.sleep(0.2) ngx.print("slow") } }
        location = /connection { return 200 $remote_port; }
        location = /a { return 200 "/a"; }
        location = /b { return 200 "/b"; }
        location / { return 404; }
    }
}
'''
    for key, value in [("MODULE", args.module.resolve()), ("ROOT", root),
                       ("PREFIX", prefix), ("MTLS_LISTEN", mtls_listen), ("ORIGIN_LISTEN", origin_listen),
                       ("TLS_PORT", tls_port), ("ORIGIN_PORT", origin_port), ("PORT", port)]:
        config = config.replace(key, str(value))
    (prefix / "nginx.conf").write_text(config)
    cmd = [args.nginx, "-p", str(prefix) + "/", "-c", "nginx.conf"]
    subprocess.run(cmd + ["-t"], check=True, env=env)
    with (prefix / "error.log").open("w+") as log:
        proc = subprocess.Popen(cmd, stderr=log, env=env)
        try:
            for _ in range(200):
                if proc.poll() is not None:
                    raise RuntimeError("worker exited during startup")
                try:
                    with socket.create_connection(("127.0.0.1", port), 0.1):
                        break
                except OSError:
                    time.sleep(0.025)
            for _ in range(3):
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/check", timeout=8) as res:
                    assert res.read() == b"ok"
        finally:
            if proc.poll() is None:
                proc.send_signal(signal.SIGQUIT)
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            log.seek(0)
            diagnostics = log.read()
            print(diagnostics, end="")
            assert proc.returncode == 0
            assert "[alert]" not in diagnostics and "[crit]" not in diagnostics
print(f"HTTP/{args.http_version} integration passed")
