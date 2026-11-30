# lua-resty-curl

`lua-resty-curl` is an asynchronous HTTP client for OpenResty. Load it with `require "resty.curl.http"`. By default, `request_uri()` sends requests through libcurl and suspends the calling Lua coroutine while the Nginx worker handles other work.

Each worker owns one libcurl multi handle. Its socket and timer callbacks register Nginx read/write events and one-shot timers. When a transfer finishes, the module posts an Nginx event to resume the waiting coroutine. Killing a waiting light thread removes the transfer’s easy handle and frees its response buffers. On cancellation, libcurl can close an otherwise idle connection so the peer observes the cancellation. Other active streams on a multiplexed connection can finish.

Each socket actively watched by the worker uses one additional file descriptor. Nginx uses this duplicate to remove its events safely when libcurl closes or reuses the original descriptor.

The API draws on `lua-resty-http-fast`. The implementation uses OpenResty, the system libcurl library, and the open-source `lua-resty-http` library. [lua-resty-http-fast API reference](https://doc.openresty.com/en/xray/priv-libs/manual/lua-resty-http-fast/)

## Build and load the module

The module has been tested on Linux with epoll, OpenResty 1.27.1.2, lua-resty-http 0.17.1, and libcurl 7.81.0 with the OpenSSL backend. Building it requires a C compiler, OpenSSL development headers, and libcurl 7.77 or later with asynchronous DNS support. At runtime, `resty.http` must be on the Lua package path. Explicit connections that use PEM client certificates also use `ngx.ssl` and `resty.sha256`, both bundled with OpenResty.

Build against the OpenResty source distribution that matches your target binary. The module uses ngx_lua coroutine cleanup hooks, so the ngx_lua source, build options, and Nginx ABI must match. Check the target build options with `openresty -V`. The example below uses the options from the tested build. Start in the `lua-resty-curl` repository root.

```sh
module_dir="$PWD"
cd /path/to/openresty-1.27.1.2
./configure --with-luajit=/usr/local/openresty/luajit \
  --with-stream --with-stream_ssl_module --with-stream_ssl_preread_module \
  --with-http_ssl_module --with-cc-opt='-O2 -DNGX_LUA_USE_ASSERT -g' \
  --add-dynamic-module="$module_dir"
make -C build/nginx-1.27.1 modules
```

The build produces `build/nginx-1.27.1/objs/ngx_http_resty_curl_module.so`. Set `load_module` at the top of the main Nginx configuration and replace the two example paths with absolute paths on your system. In this example, a request to `/example` fetches `/origin` and returns its response body. The Lua caller can choose a different URI for each request.

```nginx
load_module /path/to/ngx_http_resty_curl_module.so;
events {}
http {
    lua_package_path "/path/to/lua-resty-curl/lib/?.lua;;";
    server {
        listen 8080;
        location = /origin { return 200 "hello"; }
        location = /example {
            content_by_lua_block {
                local client = assert(require("resty.curl.http").new())
                local res, err = client:request_uri("http://127.0.0.1:8080/origin")
                if not res then
                    ngx.log(ngx.ERR, err)
                    return ngx.exit(502)
                end
                ngx.status = res.status
                ngx.print(res.body)
            }
        }
    }
}
```

## Client API

| Call | Behavior |
| --- | --- |
| `request_uri(uri, options)` | Sends a request using libcurl by default. Supports HTTP/1.0, HTTP/1.1, HTTP/2, and HTTP/3, custom methods, paths and queries, repeated request headers, and binary string bodies. Numeric and boolean bodies are converted to strings. Arrays of strings and numbers are concatenated in order. |
| `set_timeout(ms)` | Sets a total timeout for a native request. The default is 60,000 ms. On an explicit connection, the timeout applies to each cosocket operation. |
| `set_timeouts(connect, send, read)` | Sets separate cosocket timeouts for the connect, send, and read phases. Subsequent `request_uri()` calls also use these timeouts. Call `set_timeout()` to return to a single timeout. |
| `connect(options)`, `request(params)` | Open a lua-resty-http cosocket connection and send a request on it. `connect()` reports connection errors. Read the response with `res:read_body()` or stream it with `res.body_reader(size)`. |
| `request_pipeline(requests)` | Sends a batch of requests over an established HTTP/1.1 connection. Read the responses and their bodies in request order. |
| `set_keepalive(...)`, `get_reused_times()`, `close()` | Return an explicit connection to the pool, check its reuse count, or close it. Native requests reuse connections through the worker’s libcurl connection cache. Pass `keepalive = false` to close the connection after that transfer. |
| `parse_uri(...)`, `get_client_body_reader(...)` | Use the URI parser and downstream request body reader from lua-resty-http. |
| `set_proxy_options(opts)`, `get_proxy_uri(scheme, host)` | Configure or look up the proxy for a client instance. With proxy options set, `request_uri()` uses a cosocket and honors proxy authentication and `no_proxy`. |

`request_uri()` returns a table with `status`, `headers`, `body`, and `http_version`. The numeric `http_version` is the protocol used for the response (`1.0`, `1.1`, `2`, or `3`). For example, a request with `version = 2` can return `http_version = 1.1` after TLS negotiation. Explicit cosocket and pipelined responses report the version from the HTTP status line. Response header names are case-insensitive, and repeated values are preserved in arrays. HTTP 4xx and 5xx responses are returned in the same form. A transfer failure returns `nil, err`.

The default HTTP version is 1.1. Pass `{version = 2}` to request HTTP/2 with an HTTP/2-enabled libcurl. The server can negotiate HTTP/1.1. Pass `{version = 3}` with an HTTPS URL to require HTTP/3 over QUIC. This requires libcurl 7.88 or later built with HTTP/3 support. Both options require the native transport and return an error when combined with cosocket-only options.

Explicit connections also support the legacy lua-resty-http `connect(host, port)` form and Unix domain sockets. Use `proxy_request()` to forward the downstream request to the connected upstream and `proxy_response()` to relay its response to the downstream client.

### Optional transfer information

Pass `collect_info = true` to native `request_uri()` to populate `res.info`. The default is `false`, which leaves `res.info` nil. The option returns an error when combined with cosocket-only options.

```lua
local client = assert(require("resty.curl.http").new())
local res = assert(client:request_uri("https://example.com/", {
    version = 2,
    collect_info = true,
    max_response_body_size = 16 * 1024 * 1024,
}))
ngx.say(res.http_version, " ", res.info.num_connects, " ", res.info.total_time)
```

| Field in `res.info` | Meaning |
| --- | --- |
| `num_connects` | Number of successful new connections libcurl made for this transfer. A reused connection typically yields zero. |
| `primary_ip`, `primary_port` | IP address and numeric port of the connected peer, when available. |
| `namelookup_time`, `connect_time`, `appconnect_time`, `starttransfer_time`, `total_time` | Elapsed seconds from transfer start to name resolution, connection, TLS handshake, first response byte, and completion. A phase can report zero on reused connections or when it does not apply. |

### Buffering and connection pools

`request_uri()` buffers up to **8 MiB** of response body by default. Set `max_response_body_size` in bytes to raise or lower the limit for one request on either transport. Valid values are integers from zero to LuaJIT's maximum string length (2,147,483,392 bytes). A body exactly at the limit succeeds. Zero accepts only an empty body, including a HEAD response. A larger body returns `nil, err` as soon as the limit is crossed. The native transport also caps response headers at 128 KiB in total. To stream a response, call `connect()` and `request()`, then read chunks with `res.body_reader(size)`.

`request_uri()` creates a separate cosocket when you supply a request body iterator, explicit pool settings, phased timeouts, a proxy, a custom TLS server name (SNI), or an SSL session option. The libcurl and cosocket connection pools are independent.

### TLS and DNS

HTTPS verifies server certificates by default. The native transport uses libcurl’s default trust store and accepts a per-request CA certificate through `ssl_server_ca_pem`. Cosockets use the Nginx `lua_ssl_trusted_certificate` directive and return an error if given a per-request CA. Both transports support mutual TLS (mTLS) for direct connections when `ssl_client_cert_pem` and `ssl_client_priv_key_pem` are supplied together.

For hostnames, the native transport uses libcurl’s asynchronous DNS resolver. Cosockets use the Nginx `resolver` directive.

## Tests

### Test::Nginx

Run the tests from the repository root with the OpenResty binary and the dynamic module built for it. The suite requires the OpenResty echo, ngx_lua, and HTTP SSL modules, lua-resty-http 0.17.1 on the Lua package path, Perl’s `Test::Nginx` (tested with 0.30), and the `prove` and `openssl` commands. You can install the Perl test framework with `cpanm Test::Nginx`.

```sh
export TEST_NGINX_BINARY=/path/to/openresty
export TEST_NGINX_LOAD_MODULES=/path/to/ngx_http_resty_curl_module.so
prove -r t
```

The main test server listens on port 1984 by default. Set `TEST_NGINX_SERVER_PORT` to use another free port. The tests use local upstream servers, temporary TLS certificates, and Unix domain sockets. Run `prove t/upstream/*.t` for the upstream compatibility suite or `prove -v t/upstream/07-keepalive.t` for verbose output from a single file.

`t/upstream/` contains all 20 test files and 102 scenarios ported from lua-resty-http v0.17.1. HTTP client calls use `resty.curl.http`. Header utility tests exercise the shared `resty.http_headers` module directly. The `Host` header tests inspect the header received by a local server. For default-port cases, the tests redirect only the TCP connection to a local port. TLS certificates are generated at test time, and the suite runs the two mTLS scenarios originally skipped upstream. [Upstream tests](https://github.com/ledgetech/lua-resty-http/tree/v0.17.1/t) · [Upstream license](t/upstream/LICENSE)

Tests that assert exact cosocket parser errors, per-phase read timeouts, or reuse of the same cosocket pool across calls explicitly select that transport. `t/http-client.t` covers native error handling, connection reuse, concurrency, cancellation, response size limits, and isolation between the two connection pools.

### Run the existing suite over HTTP/2 and HTTP/3

With the same binary and module environment variables set, run each protocol profile from the repository root. CI runs the three profiles as separate jobs.

```sh
prove -r t                        # HTTP/1 baseline
tests/run-protocol-suite 2        # HTTP/2 over TLS
tests/run-protocol-suite 3        # HTTP/3 over QUIC
```

Each command runs the same 21 files and 113 scenarios. In the HTTP/2 and HTTP/3 profiles, the public `resty.curl.http` client sends each scenario request to a local TLS origin, and the driver checks the origin's `$server_protocol` before comparing the original status, headers, body, and logs. Native request tests also select the protocol on their outgoing requests, including concurrent transfers, connection reuse, cancellation, timeouts, response limits, and mTLS.

Tests of explicit lua-resty-http cosockets, HTTP/1 pipelining, chunk framing, and malformed status lines retain HTTP/1 on the connection where those behaviors are asserted. For the downstream cosocket body-reader and proxy cases, the HTTP/2 or HTTP/3 origin forwards the body to the original HTTP/1 fixture. The chunked-input case encodes the received DATA as HTTP/1 chunks on that hop.

The protocol fixtures use loopback addresses `127.0.0.1` and `127.0.0.2`, temporary certificates, OpenResty built with `--with-http_v2_module --with-http_v3_module`, and a libcurl with both protocols enabled. On Nginx versions before 1.29.3, the HTTP/3 authority test reads the server's debug log to check the port received in `:authority` and requires `--with-debug`. To run one file, use `tests/run-protocol-suite 3 t/http-client.t`. The additional `prove -v tests/http-versions.t` suite checks negotiation against a dual-protocol origin and rejection of a TCP-only origin in HTTP/3 mode.

### Sanitizers in CI

On pushes and pull requests, GitHub Actions runs an additional job for each protocol with the native module compiled under GCC AddressSanitizer and UndefinedBehaviorSanitizer. Each job runs the same Test::Nginx and Python integration suites, then exercises concurrent requests, timeouts, cancellation, connection closure, and binary POSTs in a short loopback load test. A sanitizer report from any worker fails the job and appears in the job log. Leak detection is disabled.

The short load test uses an origin limit of 1,000,000 requests per connection to isolate memory checks from the observed QUIC connection rotation errors. The standalone benchmark uses the default limit of 1,000. [HTTP/3 load test findings](tests/bench/RESULTS.md#http3-connection-rotation)

### Python integration test

Run this test from the repository root with Python 3 and the `openssl` command available. It uses temporary local ports and certificates.

```sh
python3 tests/integration.py /path/to/ngx_http_resty_curl_module.so --nginx /path/to/openresty
```

Pass `--http-version 2` or `--http-version 3` to run the same integration checks with the native requests sent over HTTP/2 or HTTP/3. The default is `1.1`.

A single OpenResty worker acts as both the client and the upstream server. Two upstream handlers must both receive their requests before either can respond. The test also checks that each caller receives its own response, along with binary POST bodies, repeated response headers, timeouts, cancellation propagation, response size limits, keepalive, pipelining, incremental reads, and mutual TLS.

### Performance and crash testing

On Linux, run the load test with Python 3.10+, `wrk`, `openssl`, and a build supporting the selected protocols. It starts a single-worker gateway and a separate single-worker TLS origin on loopback. The gateway uses `resty.curl.http` and checks the origin's HTTP version, request ID, status, and response bytes. Each process runs in the foreground so an unexpected exit fails the test.

```sh
python3 tests/bench/run.py "$TEST_NGINX_LOAD_MODULES" --nginx "$TEST_NGINX_BINARY"
```

For each protocol, the default run warms up for 3 seconds, serves 1 KiB GETs for 30 seconds at 64 concurrent connections, then runs mixed traffic for 60 seconds at 128 connections. In each group of 20 mixed requests, one triggers a timeout, one cancels a Lua light thread, one disables connection reuse, and one echoes a 64 KiB binary POST. The timeout and cancellation cases must complete a successful follow-up GET. Use `--protocol 3 --stress-duration 300` for a longer QUIC run.

Each stage prints a JSON record with total and successful responses per second (`rps` and `good_rps`), end-to-end latency percentiles, and separate HTTP and socket error counts. Gateway RSS and file descriptor counts are sampled before load, during load (peak), and one second after load. Throughput includes both the HTTP/1.1 hop from `wrk` to the gateway and the selected TLS protocol from the gateway to the origin.

Use `--log-dir /tmp/bench-logs` to keep the full worker logs. The runner checks a recovery request after each stage and reports each worker's PID, exit code, and any forced shutdown. It allows 90 seconds for shutdown so the local QUIC origin can drain. Unexpected errors produce a nonzero exit code. To investigate connection rotation, vary `--origin-keepalive-requests` (default 1,000). To check memory safety, build the native module with AddressSanitizer and UndefinedBehaviorSanitizer and pass `--preload "$(cc -print-file-name=libasan.so)"` when running it.

The November 2026 run covered 6.1 million measured requests and found HTTP/3 transport failures during connection rotation. [Benchmark results and reproduction commands](tests/bench/RESULTS.md)
