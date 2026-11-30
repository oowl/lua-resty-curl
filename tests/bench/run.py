"""Load-test the public OpenResty client against a separate loopback TLS origin (Linux)."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import tempfile
import time
import traceback
import urllib.request

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SMALL = "0123456789abcdef" * 64
COUNTERS = ("requests", "timeouts", "cancels", "closes", "posts")


def ports():
    # Hold both TCP ports while checking that the origin's UDP port is also free.
    for _ in range(100):
        with socket.socket() as front, socket.socket() as origin, socket.socket(type=socket.SOCK_DGRAM) as udp:
            front.bind(("127.0.0.1", 0))
            origin.bind(("127.0.0.1", 0))
            try:
                udp.bind(origin.getsockname())
            except OSError:
                continue
            return front.getsockname()[1], origin.getsockname()[1]
    raise RuntimeError("could not allocate loopback ports")


@contextlib.contextmanager
def worker(args, work, name, config, env, log_dir):
    prefix = work / name
    (prefix / "logs").mkdir(parents=True)
    (prefix / "nginx.conf").write_text(config)
    log = log_dir / (name + ".log")
    with log.open("w") as output:
        proc = subprocess.Popen([args.nginx, "-p", str(prefix) + "/", "-c", "nginx.conf"],
                                stdout=output, stderr=output, env=env)
    try:
        yield proc
    finally:
        forced_stop = False
        exited_early = proc.poll() is not None
        stopping = time.monotonic()
        if not exited_early:
            proc.send_signal(signal.SIGQUIT)
            try:
                proc.wait(timeout=args.shutdown_timeout)
            except subprocess.TimeoutExpired:
                forced_stop = True
                proc.kill()
                proc.wait()
        shutdown_seconds = time.monotonic() - stopping
        pattern = re.compile(r"\[(?:emerg|alert|crit|error)\]|AddressSanitizer|runtime error:")
        with log.open(errors="replace") as stream:
            first_error = next((line for line in stream if pattern.search(line)), "")
            detail = first_error + stream.read(3000) if first_error else ""
        print(json.dumps({"worker": name, "pid": proc.pid, "exit_code": proc.returncode,
                          "exited_early": exited_early, "forced_stop": forced_stop,
                          "shutdown_seconds": round(shutdown_seconds, 2),
                          "log_error": first_error.rstrip() or None}), flush=True)
        if proc.returncode or first_error or exited_early:
            raise RuntimeError(f"{name} PID {proc.pid} exit={proc.returncode} forced_stop={forced_stop}\n{detail}")


def get(port, path):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/{path}", timeout=8) as res:
        return res.read()


def counters(port):
    return dict(zip(COUNTERS, map(int, get(port, "stats").split()), strict=True))


def resources(pid):
    stat = Path(f"/proc/{pid}/status").read_text()
    rss = int(re.search(r"^VmRSS:\s+(\d+) kB", stat, re.M)[1])
    return rss, len(os.listdir(f"/proc/{pid}/fd"))


def load(port, gateway, origin, stage, connections, seconds, protocol):
    before = counters(port)
    rss_start, fd_start = resources(gateway.pid)
    rss_peak, fd_peak = rss_start, fd_start
    target = "mixed" if stage == "mixed" else "small"
    # wrk distributes an equal number of connections to each thread.
    threads = next(n for n in range(min(4, connections), 0, -1) if connections % n == 0)
    cmd = ["wrk", "-t", str(threads), "-c", str(connections), "-d", f"{seconds}s",
           "--timeout", "10s", "-s", str(HERE / "wrk.lua"), f"http://127.0.0.1:{port}/{target}"]
    deadline = time.monotonic() + seconds + 20
    with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as driver:
        try:
            while True:
                if gateway.poll() is not None or origin.poll() is not None:
                    raise RuntimeError("worker exited during load")
                if time.monotonic() > deadline:
                    raise RuntimeError("load generator stalled")
                rss, fds = resources(gateway.pid)
                rss_peak, fd_peak = max(rss, rss_peak), max(fds, fd_peak)
                try:
                    output, _ = driver.communicate(timeout=0.2)
                    break
                except subprocess.TimeoutExpired:
                    pass
        finally:
            if driver.poll() is None:
                driver.kill()
    if driver.returncode or "BENCH " not in output:
        raise RuntimeError(output)
    result = json.loads(output.split("BENCH ")[-1])
    # wrk can stop with a final batch still in flight. Allow it to drain before sampling.
    time.sleep(1)
    after = counters(port)
    rss_end, fd_end = resources(gateway.pid)
    successful = result["requests"] - result["errors"]["status"]
    result.update(protocol=protocol, stage=stage, concurrency=connections, gateway_pid=gateway.pid,
                  origin_pid=origin.pid, rps=round(result["requests"] / result["seconds"], 1),
                  good_rps=round(successful / result["seconds"], 1),
                  rss_mib=[round(n / 1024, 1) for n in (rss_start, rss_peak, rss_end)],
                  fds=[fd_start, fd_peak, fd_end],
                  operations={k: after[k] - before[k] for k in COUNTERS})
    print(json.dumps(result), flush=True)
    if not successful:
        raise RuntimeError(f"{protocol} {stage} produced no successful responses")
    if stage == "mixed" and not all(result["operations"][k] for k in COUNTERS):
        raise RuntimeError("mixed load did not exercise every operation")
    if get(port, "small") != SMALL.encode():
        raise RuntimeError("recovery request failed")
    return any(result["errors"].values())


def profile(args, work, log_dir, version):
    front, upstream = ports()
    protocol = {"1.1": "HTTP/1.1", "2": "HTTP/2.0", "3": "HTTP/3.0"}[version]
    common = """daemon off;
master_process off;
worker_shutdown_timeout 5s;
error_log stderr notice;
events { worker_connections 8192; }
"""
    tls = f'listen 127.0.0.1:{upstream} ssl;'
    if version == "2":
        tls += " http2 on;"
    elif version == "3":
        tls += f" listen 127.0.0.1:{upstream} quic;"
    origin_conf = common + f"""
http {{
    access_log off;
    server {{
        {tls}
        keepalive_requests {args.origin_keepalive_requests};
        ssl_protocols TLSv1.3;
        ssl_certificate "{work}/cert.pem";
        ssl_certificate_key "{work}/key.pem";
        client_body_buffer_size 128k;
        add_header X-Origin-Protocol $server_protocol always;
        add_header X-Bench-Id $http_x_bench_id always;
        location = /small {{ return 200 "{SMALL}"; }}
        location = /slow {{ content_by_lua_block {{ ngx.sleep(0.25); ngx.print("slow") }} }}
        location = /echo {{ content_by_lua_block {{ ngx.req.read_body(); ngx.print(ngx.req.get_body_data()) }} }}
    }}
}}"""
    gateway_conf = f'load_module "{args.module.resolve()}";\n' + common + f"""
http {{
    access_log off;
    lua_package_path "{ROOT}/lib/?.lua;;";
    init_by_lua_block {{
        local f = assert(io.open("{work}/cert.pem"))
        package.loaded["bench.config"] = {{
            ca = assert(f:read("*a")), version = {version}, protocol = "{protocol}",
            origin = "https://127.0.0.1:{upstream}", small = "{SMALL}",
            large = string.rep("a" .. string.char(0) .. "b!", 16384),
            requests = 0, timeouts = 0, cancels = 0, closes = 0, posts = 0,
        }}
        f:close()
    }}
    server {{
        listen 127.0.0.1:{front};
        keepalive_requests 1000000;
        location = /stats {{ content_by_lua_block {{
            local b = require "bench.config"
            ngx.say(b.requests, " ", b.timeouts, " ", b.cancels, " ", b.closes, " ", b.posts)
        }} }}
        location / {{ content_by_lua_file "{HERE}/gateway.lua"; }}
    }}
}}"""
    gateway_env = os.environ.copy()
    if args.preload:
        gateway_env["LD_PRELOAD"] = args.preload
    with worker(args, work, "origin-" + version, origin_conf, None, log_dir) as origin:
        with worker(args, work, "gateway-" + version, gateway_conf, gateway_env, log_dir) as gateway:
            for _ in range(100):
                if origin.poll() is not None or gateway.poll() is not None:
                    raise RuntimeError("startup failed")
                try:
                    counters(front)
                    with socket.create_connection(("127.0.0.1", upstream), timeout=0.5):
                        pass
                    break
                except OSError:
                    time.sleep(0.05)
            else:
                raise RuntimeError("workers did not become ready")
            if get(front, "small") != SMALL.encode():
                raise RuntimeError("initial protocol check failed")
            failed_stages = []
            for stage, concurrency, duration in [("warmup", args.connections, 3),
                                                 ("steady", args.connections, args.duration),
                                                 ("mixed", args.stress_connections, args.stress_duration)]:
                if load(front, gateway, origin, stage, concurrency, duration, protocol):
                    failed_stages.append(stage)
            if failed_stages:
                raise RuntimeError(f"{protocol} reported load errors during {', '.join(failed_stages)}")
    print(json.dumps({"protocol": protocol, "graceful_exit": True}), flush=True)


def positive(s):
    value = int(s)
    if value <= 0:
        raise argparse.ArgumentTypeError("expected a positive integer")
    return value


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("module", type=Path)
    parser.add_argument("--nginx", default="openresty")
    parser.add_argument("--protocol", choices=["1.1", "2", "3"], nargs="+", default=["1.1", "2", "3"])
    parser.add_argument("--connections", type=positive, default=64)
    parser.add_argument("--stress-connections", type=positive, default=128)
    parser.add_argument("--duration", type=positive, default=30)
    parser.add_argument("--stress-duration", type=positive, default=60)
    parser.add_argument("--shutdown-timeout", type=positive, default=90,
                        help="seconds to wait for each worker to exit after SIGQUIT")
    parser.add_argument("--origin-keepalive-requests", type=positive, default=1000,
                        help="maximum requests per origin connection (default: 1000)")
    parser.add_argument("--preload", help="LD_PRELOAD for the gateway process, for sanitizer builds")
    parser.add_argument("--log-dir", type=Path, help="keep worker logs in a new subdirectory of this path")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="resty-curl-bench-") as directory:
        work = Path(directory)
        log_dir = work
        if args.log_dir:
            args.log_dir.mkdir(parents=True, exist_ok=True)
            log_dir = Path(tempfile.mkdtemp(dir=args.log_dir, prefix="resty-curl-logs-"))
            print(json.dumps({"log_dir": str(log_dir.resolve())}), flush=True)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                        "-nodes", "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1",
                        "-keyout", str(work / "key.pem"), "-out", str(work / "cert.pem")],
                       check=True, stderr=subprocess.DEVNULL)
        failures = []
        for version in dict.fromkeys(args.protocol):
            try:
                profile(args, work, log_dir, version)
            except (RuntimeError, OSError, subprocess.SubprocessError) as exc:
                traceback.print_exception(type(exc), exc, exc.__traceback__)
                failures.append(version)
        if failures:
            raise SystemExit("Load test failed for HTTP/" + ", HTTP/".join(failures))
