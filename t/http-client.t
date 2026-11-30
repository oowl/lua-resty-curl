use strict;
use warnings;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use Test::Nginx::Socket::Lua;

my $tls = tempdir(TMPDIR => 1, CLEANUP => 1);
system('openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
       '-nodes', '-days', '1', '-subj', '/CN=localhost',
       '-addext', 'subjectAltName=IP:127.0.0.1,DNS:localhost',
       '-keyout', "$tls/key.pem", '-out', "$tls/cert.pem") == 0
    or die "could not generate the local TLS fixture";
$ENV{TEST_NGINX_TLS_DIR} = $tls;

add_block_preprocessor(sub {
    my ($block) = @_;
    my $http_config = $block->http_config // '';
    $block->set_value('http_config', qq{lua_package_path "$Bin/../tests/lib/?.lua;$Bin/../lib/?.lua;;";\n} . $http_config);
    $block->set_value('no_error_log', "[error]\n[crit]\n[alert]\n[emerg]");
});

repeat_each(1);
plan tests => repeat_each() * blocks() * 6;
run_tests();

__DATA__

=== TEST 1: native request preserves binary data, query parameters and repeated headers
--- config
    location = /echo {
        content_by_lua_block {
            ngx.req.read_body()
            ngx.header["X-Repeat"] = {"alpha", "beta"}
            ngx.print(ngx.req.get_method(), "|", ngx.var.http_x_test, "|",
                      ngx.req.get_uri_args().q, "|", ngx.req.get_body_data())
        }
    }
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local url = "http://127.0.0.1:" .. ngx.var.server_port .. "/echo?old=1"
            local res = assert(request(c, url, {
                method = "POST", query = {q = "a b"}, headers = {["X-Test"] = "sent"},
                body = {"a", string.char(0), "b"},
            }))
            ngx.say(res.status)
            ngx.say((res.body:gsub("%z", "<NUL>")))
            ngx.say(table.concat(res.headers["x-RePeAt"], ","))
        }
    }
--- request
GET /t
--- response_body
200
POST|sent|a b|a<NUL>b
alpha,beta

=== TEST 2: simultaneous native requests on the same worker resume the right coroutine
--- http_config
    init_by_lua_block {
        local semaphore = require "ngx.semaphore"
        package.loaded["test.barrier"] = {
            first = assert(semaphore.new()), second = assert(semaphore.new()),
        }
    }
--- config
    location = /origin {
        content_by_lua_block {
            local gate = require "test.barrier"
            local id = ngx.var.arg_id
            local peer = id == "first" and "second" or "first"
            gate[id]:post()
            assert(gate[peer]:wait(2))
            ngx.print(id)
        }
    }
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local url = "http://127.0.0.1:" .. ngx.var.server_port .. "/origin?id="
            local function fetch(id)
                return assert(request(c, url .. id)).body
            end
            local first = ngx.thread.spawn(fetch, "first")
            local second = ngx.thread.spawn(fetch, "second")
            local ok1, body1 = ngx.thread.wait(first)
            local ok2, body2 = ngx.thread.wait(second)
            assert(ok1, body1)
            assert(ok2, body2)
            ngx.say(body1, "/", body2)
        }
    }
--- request
GET /t
--- response_body
first/second

=== TEST 3: native connection reuse and keepalive opt-out
--- config
    location = /id { return 200 $remote_port; }
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local url = "http://127.0.0.1:" .. ngx.var.server_port .. "/id"
            local first = assert(request(c, url, {collect_info = true}))
            local last = assert(request(c, url, {keepalive = false, collect_info = true}))
            local fresh = assert(request(c, url))
            local version = tonumber(os.getenv("RESTY_CURL_TEST_VERSION")) or 1.1
            assert(first.http_version == version and fresh.http_version == version)
            assert(first.info.num_connects == 1 and last.info.num_connects == 0)
            assert(first.info.primary_ip == (version == 1.1 and "127.0.0.1" or "127.0.0.2"))
            local port = version == 1.1 and ngx.var.server_port or ngx.var.matrix_client_port
            assert(last.info.primary_port == tonumber(port))
            for _, field in ipairs({"namelookup_time", "connect_time", "appconnect_time",
                                    "starttransfer_time", "total_time"}) do
                assert(first.info[field] >= 0, field)
            end
            assert(first.info.total_time > 0 and first.info.total_time >= first.info.starttransfer_time)
            assert(fresh.info == nil)
            ngx.say("reused: ", first.body == last.body)
            ngx.say("closed: ", last.body ~= fresh.body)
        }
    }
--- request
GET /t
--- response_body
reused: true
closed: true

=== TEST 4: an HTTP error is a response and HEAD has an empty body
--- config
    location = /unavailable { return 503 "maintenance"; }
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local url = "http://127.0.0.1:" .. ngx.var.server_port .. "/unavailable"
            local res = assert(request(c, url))
            local head = assert(request(c, url, {method = "HEAD"}))
            ngx.say(res.status, " ", res.body)
            ngx.say(head.status, " ", #head.body)
        }
    }
--- request
GET /t
--- response_body
503 maintenance
503 0

=== TEST 5: a native timeout returns an error and the next transfer succeeds
--- config
    location = /slow { content_by_lua_block { ngx.sleep(1) } }
    location = /ok { return 200 "ready"; }
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local base = "http://127.0.0.1:" .. ngx.var.server_port
            c:set_timeout(75)
            local res, err = request(c, base .. "/slow")
            assert(res == nil and err and err:lower():find("time", 1, true), err)
            c:set_timeout(2000)
            ngx.say(assert(request(c, base .. "/ok")).body)
        }
    }
--- request
GET /t
--- response_body
ready

=== TEST 6: cancelling a transfer reaches the upstream while a sibling transfer completes
--- http_config
    init_by_lua_block {
        local semaphore = require "ngx.semaphore"
        package.loaded["test.cancel"] = {
            started = assert(semaphore.new()), aborted = assert(semaphore.new()),
            sibling_started = assert(semaphore.new()), release_sibling = assert(semaphore.new()),
        }
    }
--- config
    location = /pending {
        lua_check_client_abort on;
        content_by_lua_block {
            local signals = require "test.cancel"
            ngx.ctx.pending = true
            signals.pending_port = ngx.var.remote_port
            local function aborted()
                if ngx.ctx.pending then
                    ngx.ctx.pending = false
                    signals.aborted:post()
                end
            end
            assert(ngx.on_abort(aborted))
            signals.started:post()
            -- A reset ends this stream even if the underlying connection is still in use.
            for _ = 1, 200 do
                ngx.print("pending")
                if not ngx.flush(true) then return aborted() end
                ngx.sleep(0.02)
            end
            ngx.ctx.pending = false
        }
        log_by_lua_block {
            if ngx.ctx.pending then require("test.cancel").aborted:post() end
        }
    }
    location = /sibling {
        content_by_lua_block {
            local signals = require "test.cancel"
            signals.sibling_port = ngx.var.remote_port
            signals.sibling_started:post()
            assert(signals.release_sibling:wait(2))
            ngx.print("survived")
        }
    }
    location = /ok { return 200 "ready"; }
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local base = "http://127.0.0.1:" .. ngx.var.server_port
            local signals = require "test.cancel"
            local child = ngx.thread.spawn(function()
                assert(request(c, base .. "/pending"))
            end)
            assert(signals.started:wait(2))
            local sibling = ngx.thread.spawn(function()
                return assert(request(c, base .. "/sibling")).body
            end)
            assert(signals.sibling_started:wait(2))
            if os.getenv("RESTY_CURL_TEST_VERSION") then
                assert(signals.sibling_port == signals.pending_port, "expected multiplexed streams")
            end
            assert(ngx.thread.kill(child))
            signals.release_sibling:post()
            local ok, body = ngx.thread.wait(sibling)
            assert(ok and body == "survived", body)
            assert(signals.aborted:wait(2))
            ngx.say(assert(request(c, base .. "/ok")).body)
        }
    }
--- request
GET /t
--- response_body
ready

=== TEST 7: native response limits for body size and aggregate header size
--- config
    location = /body {
        content_by_lua_block {
            local extra = ngx.var.arg_over and 1 or 0
            ngx.print(string.rep("x", 8 * 1024 * 1024 + extra))
        }
    }
    location = /headers {
        content_by_lua_block {
            for i = 1, 9 do
                ngx.header["X-Pad-" .. i] = string.rep("x", 16 * 1024)
            end
            ngx.print("small")
        }
    }
    location = /three { return 200 "abc"; }
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local base = "http://127.0.0.1:" .. ngx.var.server_port
            ngx.say(#assert(request(c, base .. "/body")).body)
            for _, path in ipairs({"/body?over=1", "/headers"}) do
                local res, err = request(c, base .. path)
                assert(res == nil)
                ngx.say(err)
            end
            local url = base .. "/three"
            local function small(limit)
                return request(c, url, {max_response_body_size = limit})
            end
            local child = ngx.thread.spawn(small, 2)
            assert(assert(small(3)).body == "abc")
            local ok, res, err = ngx.thread.wait(child)
            assert(ok and res == nil and err == "response body exceeds 2 bytes", err)
            assert(assert(small(0x7fffff00)).body == "abc")
            assert(not small(0))
            assert(assert(request(c, url, {method = "HEAD", max_response_body_size = 0})).body == "")
            assert(#assert(request(c, base .. "/body?over=1", {max_response_body_size = 8388609})).body == 8388609)
            assert(not request(c, base .. "/body?over=1"))
            for _, invalid in ipairs({-1, 1.5, "8", false, math.huge, 0/0, 2^31}) do
                local res, err = small(invalid)
                assert(not res and err == "invalid max_response_body_size", err)
            end
        }
    }
--- request
GET /t
--- response_body
8388608
response body exceeds 8 MiB
response headers exceed 128 KiB

=== TEST 8: cosocket pipeline, incremental body reads and pooled connection reuse
--- config
    location = /one { return 200 "ab"; }
    location = /two { return 200 "cd"; }
    location = /t {
        content_by_lua_block {
            local http = require "resty.curl.http"
            local opts = {scheme = "http", host = "127.0.0.1", port = tonumber(ngx.var.server_port)}
            local c = assert(http.new())
            assert(c:connect(opts))
            local responses = assert(c:request_pipeline({{path = "/one"}, {path = "/two"}}))
            for _, res in ipairs(responses) do
                assert(res.http_version == 1.1)
                ngx.say(res.status, " ", assert(res:read_body()))
            end
            assert(c:set_keepalive())
            local next_client = assert(http.new())
            assert(next_client:connect(opts))
            ngx.say("reused: ", next_client:get_reused_times() > 0)
            local res = assert(next_client:request({path = "/one"}))
            assert(res.http_version == 1.1)
            ngx.say(assert(res.body_reader(1)))
            ngx.say(assert(res.body_reader(1)))
            assert(next_client:close())
        }
    }
--- request
GET /t
--- response_body
200 ab
200 cd
reused: true
a
b

=== TEST 9: phased timeouts select a separate cosocket and set_timeout restores libcurl
--- http_config
    lua_socket_log_errors off;
--- config
    location = /id { return 200 $remote_port; }
    location = /legacy {
        content_by_lua_block {
            local sock = assert(ngx.req.socket(true))
            assert(sock:send("HTTP/1.0 200 OK\r\nConnection: close\r\n\r\nabc"))
            if ngx.var.arg_slow then ngx.sleep(0.5) end
        }
    }
    location = /chunked {
        content_by_lua_block {
            ngx.print("ab")
            ngx.flush(true)
            ngx.print("c")
        }
    }
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local url = "http://127.0.0.1:" .. ngx.var.server_port .. "/id"
            local function id()
                if c.timeouts then return assert(c:request_uri(url)).body end
                return assert(request(c, url)).body
            end
            local native = id()
            c:set_timeouts(2000, 2000, 2000)
            ngx.say("separate pool: ", id() ~= native)
            local legacy = url:gsub("/id$", "/legacy")
            local r = assert(c:request_uri(legacy, {max_response_body_size = 3}))
            assert(r.http_version == 1.0 and r.body == "abc" and r.info == nil)
            local over, err = c:request_uri(legacy, {max_response_body_size = 2})
            assert(over == nil and err == "response body exceeds 2 bytes", err)
            local info
            info, err = c:request_uri(url, {collect_info = true})
            assert(not info and err == "collect_info requires the native transport", err)
            local chunked = url:gsub("/id$", "/chunked")
            assert(assert(c:request_uri(chunked, {max_response_body_size = 3})).body == "abc")
            over, err = c:request_uri(chunked, {max_response_body_size = 2})
            assert(not over and err == "response body exceeds 2 bytes", err)
            c:set_timeouts(2000, 2000, 100)
            local partial
            partial, err = c:request_uri(legacy .. "?slow=1")
            assert(not partial and err == "timeout", err)
            c:set_timeout(2000)
            ngx.say("original connection: ", id() == native)
            assert(assert(c:request_uri(legacy)).http_version == 1.0)
        }
    }
--- request
GET /t
--- response_body
separate pool: true
original connection: true

=== TEST 10: native and cosocket clients authenticate to a local mTLS upstream
--- matrix_tls_origin: yes
--- http_config
    lua_ssl_trusted_certificate "$TEST_NGINX_TLS_DIR/cert.pem";
    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1 ssl;
        ssl_certificate "$TEST_NGINX_TLS_DIR/cert.pem";
        ssl_certificate_key "$TEST_NGINX_TLS_DIR/key.pem";
        ssl_client_certificate "$TEST_NGINX_TLS_DIR/cert.pem";
        ssl_verify_client on;
        location = /secure { return 200 $ssl_client_verify; }
    }
--- config
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local function pem(name)
                local file = assert(io.open("$TEST_NGINX_TLS_DIR/" .. name))
                local value = assert(file:read("*a"))
                file:close()
                return value
            end
            local port = $TEST_NGINX_RAND_PORT_1
            local url = "https://127.0.0.1:" .. port .. "/secure"
            local c = assert(require("resty.curl.http").new())
            local opts = {
                ssl_client_cert_pem = pem("cert.pem"), ssl_client_priv_key_pem = pem("key.pem"),
            }
            local untrusted, err = request(c, url, opts)
            assert(untrusted == nil and err)
            opts.ssl_server_ca_pem = pem("cert.pem")
            ngx.say(assert(request(c, url, opts)).body)
            local anonymous = request(c, url, {ssl_server_ca_pem = opts.ssl_server_ca_pem})
            ngx.say("anonymous rejected: ", anonymous == nil or anonymous.status ~= 200)

            assert(c:connect({scheme = "https", host = "127.0.0.1", port = port,
                ssl_server_name = "localhost", ssl_client_cert_pem = opts.ssl_client_cert_pem,
                ssl_client_priv_key_pem = opts.ssl_client_priv_key_pem}))
            local res = assert(c:request({path = "/secure"}))
            ngx.say(assert(res:read_body()))
            assert(c:close())
        }
    }
--- request
GET /t
--- response_body
SUCCESS
anonymous rejected: true
SUCCESS

=== TEST 11: native request_uri rejects malformed upstream status lines and can recover
--- config
    location = /bad {
        content_by_lua_block {
            local lines = {version = "TEAPOT/1.1 OMG", status = "HTTP/1.1 OMG"}
            local sock = assert(ngx.req.socket(true))
            assert(sock:send(lines[ngx.var.arg_field] .. "\r\nConnection: close\r\n\r\n"))
        }
    }
    location = /ok { return 200 "ready"; }
    location = /t {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local base = "http://127.0.0.1:" .. ngx.var.server_port
            for _, field in ipairs({"version", "status"}) do
                local res, err = c:request_uri(base .. "/bad?field=" .. field)
                assert(res == nil and type(err) == "string" and #err > 0)
            end
            ngx.say(assert(request(c, base .. "/ok")).body)
        }
    }
--- request
GET /t
--- response_body
ready
