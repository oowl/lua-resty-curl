use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../t/upstream";
use TLSFixture;
use Test::Nginx::Socket::Lua;

$ENV{TEST_NGINX_TLS_DIR} = TLSFixture::generate();

add_block_preprocessor(sub {
    my ($block) = @_;
    my $http_config = $block->http_config // '';
    $block->set_value('http_config', qq{lua_package_path "$Bin/../lib/?.lua;;";\n} . $http_config);
});

repeat_each(1);
plan tests => repeat_each() * blocks() * 3;
run_tests();

__DATA__

=== TEST 1: the same TLS origin receives HTTP/2 over TCP and HTTP/3 over QUIC
--- http_config
    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1 ssl;
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1 quic;
        http2 on;
        ssl_protocols TLSv1.3;
        ssl_certificate "$TEST_NGINX_TLS_DIR/server.crt";
        ssl_certificate_key "$TEST_NGINX_TLS_DIR/server.key";
        location = /echo {
            content_by_lua_block {
                ngx.req.read_body()
                ngx.header["X-Origin-Protocol"] = ngx.var.server_protocol
                ngx.status = 201
                ngx.print(ngx.req.get_method(), "|", ngx.var.arg_q, "|", ngx.req.get_body_data())
            }
        }
    }
--- config
    location = /t {
        content_by_lua_block {
            local c = assert(require("resty.curl.http").new())
            c:set_timeout(3000)
            local file = assert(io.open("$TEST_NGINX_TLS_DIR/ca.crt"))
            local ca = assert(file:read("*a"))
            file:close()
            local url = "https://127.0.0.1:$TEST_NGINX_RAND_PORT_1/echo"
            for _, version in ipairs({2, 3}) do
                local res = assert(c:request_uri(url, {
                    version = version, method = "POST", query = {q = "v" .. version},
                    body = "a" .. string.char(0) .. "b", ssl_server_ca_pem = ca,
                    keepalive = false,
                }))
                assert(res.http_version == version)
                ngx.say(res.status, " ", res.headers["X-Origin-Protocol"], " ",
                        (res.body:gsub("%z", "<NUL>")))
            end
        }
    }
--- request
GET /t
--- response_body
201 HTTP/2.0 POST|v2|a<NUL>b
201 HTTP/3.0 POST|v3|a<NUL>b
--- no_error_log
[error]

=== TEST 2: HTTP/3 cannot fall back to a working HTTPS endpoint on TCP
--- http_config
    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1 ssl;
        ssl_certificate "$TEST_NGINX_TLS_DIR/server.crt";
        ssl_certificate_key "$TEST_NGINX_TLS_DIR/server.key";
        location / { return 200 $server_protocol; }
    }
--- config
    location = /t {
        content_by_lua_block {
            local c = assert(require("resty.curl.http").new())
            c:set_timeout(500)
            local url = "https://127.0.0.1:$TEST_NGINX_RAND_PORT_1/"
            local opts = {ssl_verify = false, version = 2}
            local fallback = assert(c:request_uri(url, opts))
            assert(fallback.http_version == 1.1)
            ngx.say(fallback.body)
            opts.version = 3
            local res, err = c:request_uri(url, opts)
            assert(res == nil and type(err) == "string" and #err > 0, "expected a QUIC failure")
            ngx.say("QUIC failed")
        }
    }
--- request
GET /t
--- response_body
HTTP/1.1
QUIC failed
--- no_error_log
[error]

=== TEST 3: incompatible scheme and cosocket options fail before connecting
--- config
    location = /t {
        content_by_lua_block {
            local c = assert(require("resty.curl.http").new())
            local res, err = c:request_uri("http://127.0.0.1/", {version = 3})
            assert(res == nil)
            ngx.say(err)
            c:set_timeouts(1000, 1000, 1000)
            for _, version in ipairs({2, 3}) do
                res, err = c:request_uri("https://127.0.0.1/", {version = version})
                assert(res == nil)
                ngx.say(err)
            end
        }
    }
--- request
GET /t
--- response_body
HTTP/3 requires HTTPS
HTTP/2 and HTTP/3 require the native transport
HTTP/2 and HTTP/3 require the native transport
--- no_error_log
[error]
