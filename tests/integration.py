"""Run against a matching OpenResty binary and dynamic module."""
import argparse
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
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]

with tempfile.TemporaryDirectory() as directory:
    prefix = Path(directory)
    (prefix / "logs").mkdir()
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1,DNS:localhost",
        "-keyout", "key.pem", "-out", "cert.pem",
    ], cwd=prefix, check=True, stderr=subprocess.DEVNULL)
    with socket.socket() as a, socket.socket() as b:
        for sock in (a, b):
            sock.bind(("127.0.0.1", 0))
        port, tls_port = a.getsockname()[1], b.getsockname()[1]

    config = '''
load_module "MODULE";
daemon off;
master_process off;
error_log stderr notice;
events { worker_connections 256; }
http {
    lua_ssl_trusted_certificate "PREFIX/cert.pem";
    lua_package_path "ROOT/lib/?.lua;;";
    server {
        listen 127.0.0.1:TLS_PORT ssl;
        ssl_certificate "PREFIX/cert.pem";
        ssl_certificate_key "PREFIX/key.pem";
        ssl_client_certificate "PREFIX/cert.pem";
        ssl_verify_client on;
        location = /secure { return 200 $ssl_client_verify; }
    }
    server {
        listen 127.0.0.1:PORT;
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
                assert(ngx.on_abort(function() package.loaded.cancelled:post() end))
                package.loaded.started:post()
                ngx.sleep(1)
            }
        }
        location = /slow { content_by_lua_block { ngx.sleep(0.2) ngx.print("slow") } }
        location = /connection { return 200 $connection; }
        location = /a { return 200 "/a"; }
        location = /b { return 200 "/b"; }
        location / { return 404; }
    }
}
'''
    for key, value in [("MODULE", args.module.resolve()), ("ROOT", root),
                       ("PREFIX", prefix), ("TLS_PORT", tls_port), ("PORT", port)]:
        config = config.replace(key, str(value))
    (prefix / "nginx.conf").write_text(config)
    cmd = [args.nginx, "-p", str(prefix) + "/", "-c", "nginx.conf"]
    subprocess.run(cmd + ["-t"], check=True)
    with (prefix / "error.log").open("w+") as log:
        proc = subprocess.Popen(cmd, stderr=log)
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
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            log.seek(0)
            diagnostics = log.read()
            print(diagnostics, end="")
            assert proc.returncode == 0
            assert "[alert]" not in diagnostics and "[crit]" not in diagnostics
print("integration passed")
