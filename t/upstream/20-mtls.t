use Test::Nginx::Socket::Lua 'no_plan';
use Cwd qw(cwd);
use FindBin qw($Bin);
use lib $Bin;
use TLSFixture;

our $tls = TLSFixture::generate();
our $HtmlDir = html_dir();
my $pwd = cwd();

our $mtls_http_config = qq{
    lua_package_path "$pwd/lib/?.lua;;";
    server {
        listen unix:$HtmlDir/mtls.sock ssl;
        ssl_certificate "$tls/server.crt";
        ssl_certificate_key "$tls/server.key";
        ssl_client_certificate "$tls/ca.crt";
        ssl_verify_client on;
        server_name example.com;
        location / { echo -n "hello, \$ssl_client_s_dn"; }
    }
};

run_tests();

__DATA__

=== TEST 1: Connection fails during handshake without client cert and key
--- http_config eval: $::mtls_http_config
--- config eval
"
lua_ssl_trusted_certificate $::tls/ca.crt;
location /t {
    content_by_lua_block {
        local httpc = assert(require('resty.curl.http').new())

        local ok, err = httpc:connect {
          scheme = 'https',
          host = 'unix:$::HtmlDir/mtls.sock',
          ssl_server_name = 'example.com',
        }

        if ok and not err then
          local res, err = assert(httpc:request {
            method = 'GET',
            path = '/',
            headers = {
              ['Host'] = 'example.com',
            },
          })

          ngx.status = res.status -- expect 400
        end

        httpc:close()
    }
}
"
--- request
GET /t
--- error_code: 400
--- no_error_log
[error]
[warn]


=== TEST 2: Connection fails during handshake with an invalid private key
--- http_config eval: $::mtls_http_config
--- config eval
"
lua_ssl_trusted_certificate $::tls/ca.crt;
location /t {
    content_by_lua_block {
        local f = assert(io.open('$::tls/client.crt'))
        local cert_data = f:read('*a')
        f:close()

        local ssl = require('ngx.ssl')

        local cert = assert(ssl.parse_pem_cert(cert_data))

        local httpc = assert(require('resty.curl.http').new())

        local ok, err = httpc:connect {
          scheme = 'https',
          host = 'unix:$::HtmlDir/mtls.sock',
          ssl_server_name = 'example.com',
          ssl_client_cert = cert,
          ssl_client_priv_key = 'foo',
        }

        if ok and not err then
          local res, err = assert(httpc:request {
            method = 'GET',
            path = '/',
            headers = {
              ['Host'] = 'example.com',
            },
          })

          ngx.say(res:read_body())
        end

        httpc:close()
    }
}
"
--- request
GET /t
--- error_code: 200
--- error_log eval
[qr/could not set client certificate: (?:bad client pkey type|bad pkey arg: cdata expected, got string)/]
--- response_body_unlike: hello, CN=foo@example.com,O=OpenResty,ST=California,C=US


=== TEST 3: Connection succeeds with client cert and key.
--- http_config eval: $::mtls_http_config
--- config eval
"
lua_ssl_trusted_certificate $::tls/ca.crt;

location /t {
    content_by_lua_block {
        local f = assert(io.open('$::tls/client.crt'))
        local cert_data = f:read('*a')
        f:close()

        f = assert(io.open('$::tls/client.key'))
        local key_data = f:read('*a')
        f:close()

        local ssl = require('ngx.ssl')

        local cert = assert(ssl.parse_pem_cert(cert_data))
        local key = assert(ssl.parse_pem_priv_key(key_data))

        local httpc = assert(require('resty.curl.http').new())

        local ok, err = httpc:connect {
          scheme = 'https',
          host = 'unix:$::HtmlDir/mtls.sock',
          ssl_server_name = 'example.com',
          ssl_client_cert = cert,
          ssl_client_priv_key = key,
        }

        if ok and not err then
          local res, err = assert(httpc:request {
            method = 'GET',
            path = '/',
            headers = {
              ['Host'] = 'example.com',
            },
          })

          ngx.say(res:read_body())
        end

        httpc:close()
    }
}
"
--- request
GET /t
--- no_error_log
[error]
[warn]
--- response_body
hello, CN=foo@example.com,O=OpenResty,ST=California,C=US

