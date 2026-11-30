use Test::Nginx::Socket::Lua 'no_plan';
use Cwd qw(cwd);
use FindBin qw($Bin);
use lib $Bin;
use TLSFixture;

$ENV{TEST_NGINX_TLS_DIR} = TLSFixture::generate();
my $pwd = cwd();
our $HttpConfig = qq{lua_package_path "$pwd/tests/lib/?.lua;$pwd/lib/?.lua;;";};

# Capture the actual Host header at an unprivileged local HTTP or TLS listener.
# For the standard-port cases only, redirect the TCP dial to the fixture while
# leaving the HTTP authority and TLS peer name intact.
our $Origin = $HttpConfig . q{
    lua_ssl_trusted_certificate "$TEST_NGINX_TLS_DIR/ca.crt";
    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1;
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_2 ssl;
        ssl_certificate "$TEST_NGINX_TLS_DIR/server.crt";
        ssl_certificate_key "$TEST_NGINX_TLS_DIR/server.key";
        error_log logs/authority.log debug;
        location / {
            content_by_lua_block {
                if ngx.var.server_protocol ~= "HTTP/3.0" then return ngx.print(ngx.var.http_host) end
                if ngx.config.nginx_version >= 1029003 then
                    return ngx.print(ngx.var.host, ":", ngx.var.request_port)
                end
                -- Nginx 1.27 exposes the full QUIC :authority only in its debug trace.
                local log = assert(io.open(ngx.config.prefix() .. "logs/authority.log"))
                local authority
                for line in log:lines() do
                    authority = line:match([[http3 authority "([^"]+)"]]) or authority
                end
                log:close()
                assert(authority, "the HTTP/3 authority test needs a debug build")
                ngx.print(authority)
            }
        }
    }
};
our $DefaultPort = q{
    location /lua {
        content_by_lua_block {
            local c = assert(require("resty.curl.http").new())
            local scheme = ngx.var.arg_scheme
            local tls = scheme == "https"
            local connect = c.sock.connect
            c.sock.connect = function(sock, host, port, opts)
                assert(host == "example.com" and port == (tls and 443 or 80))
                return connect(sock, "127.0.0.1",
                               tls and $TEST_NGINX_RAND_PORT_2 or $TEST_NGINX_RAND_PORT_1, opts)
            end
            assert(c:connect({ scheme = scheme, host = "example.com" }))
            local res = assert(c:request({path = "/"}))
            ngx.say(assert(res:read_body()))
            assert(c:close())
        }
    }
};
our $NonDefaultPort = q{
    location /lua {
        content_by_lua_block {
            local request = require("protocol_client").request
            local c = assert(require("resty.curl.http").new())
            local scheme = ngx.var.arg_scheme
            local port = scheme == "https" and $TEST_NGINX_RAND_PORT_2 or $TEST_NGINX_RAND_PORT_1
            local authority = "127.0.0.1:" .. port
            local res
            if scheme == "https" then
                res = assert(request(c, "https://" .. authority,
                              {ssl_verify = false}))
            else
                res = assert(c:request_uri("http://" .. authority, {ssl_verify = false}))
            end
            assert(res.body == authority, "expected " .. authority .. ", got " .. res.body)
            ngx.say(true)
        }
    }
};

run_tests();

__DATA__
=== TEST 1: Default HTTP port is not added to Host header
--- http_config eval: $::Origin
--- config eval: $::DefaultPort
--- request
GET /lua?scheme=http
--- response_body
example.com
--- no_error_log
[error]

=== TEST 2: Default HTTPS port is not added to Host header
--- http_config eval: $::Origin
--- config eval: $::DefaultPort
--- request
GET /lua?scheme=https
--- response_body
example.com
--- no_error_log
[error]

=== TEST 3: Non-default HTTP port is added to Host header
--- http_config eval: $::Origin
--- config eval: $::NonDefaultPort
--- request
GET /lua?scheme=http
--- response_body
true
--- no_error_log
[error]

=== TEST 4: Non-default HTTPS port is added to Host header
--- matrix_tls_origin: yes
--- http_config eval: $::Origin
--- config eval: $::NonDefaultPort
--- request
GET /lua?scheme=https
--- response_body
true
--- no_error_log
[error]

=== TEST 5: No host header on a unix domain socket returns a useful error.
--- http_config eval: $::HttpConfig
--- config
    location /a {
        content_by_lua_block {
            local http = require "resty.curl.http"
            local httpc = http.new()

            local res, err = httpc:connect("unix:$TEST_NGINX_SERVER_ROOT/html/test.sock")
            if not res then
                ngx.log(ngx.ERR, err)
            end

            local res, err = httpc:request({ path = "/" })
            if not res then
                ngx.say(err)
            else
                ngx.say(res:read_body())
            end
        }
    }
--- tcp_listen: $TEST_NGINX_SERVER_ROOT/html/test.sock
--- tcp_reply: OK
--- request
GET /a
--- no_error_log
[error]
--- response_body
Unable to generate a useful Host header for a unix domain socket. Please provide one.

=== TEST 6: Host header is correct when http_proxy is used
--- http_config eval: $::Origin
--- config
    location /lua {
        content_by_lua_block {
            local c = assert(require("resty.curl.http").new())
            c:set_proxy_options({ http_proxy = "http://127.0.0.1:$TEST_NGINX_RAND_PORT_1" })
            local res = assert(c:request_uri("http://example.test:8081/"))
            ngx.say(res.body)
        }
    }
--- request
GET /lua
--- response_body
example.test:8081
--- no_error_log
[error]
