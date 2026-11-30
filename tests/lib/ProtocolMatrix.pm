package ProtocolMatrix;
use strict;
use warnings;
use Cwd qw(cwd);
use Test::Nginx::Util ();

my $version = $ENV{RESTY_CURL_TEST_VERSION};
die "expected a protocol matrix version of 2 or 3" unless $version =~ /^[23]$/;
my $root = cwd();
my $listen = $version == 2 ? 'ssl' : 'quic';
my $http2 = $version == 2 ? 'http2 on;' : '';

Test::Nginx::Util::add_block_preprocessor(sub {
    my ($block) = @_;
    my $config = $block->config;
    my $http = $block->http_config // '';
    # Existing TLS origins for mTLS and Host tests also receive native requests.
    if ($block->matrix_tls_origin) {
        my ($tls_port) = $http =~ /listen 127\.0\.0\.1:(\$TEST_NGINX_RAND_PORT_\d+) ssl;/
            or die "missing TLS fixture listener";
        $http =~ s/\Q$tls_port\E/\$TEST_NGINX_MATRIX_TLS_PORT/g;
        $config =~ s/\Q$tls_port\E/\$TEST_NGINX_MATRIX_TLS_PORT/g;
        $http =~ s{(listen 127\.0\.0\.1:\$TEST_NGINX_MATRIX_TLS_PORT ssl;)}
                  {$1\n $http2\n ssl_protocols TLSv1.3;\n}g;
        if ($version == 3) {
            $http =~ s{(listen 127\.0\.0\.1:(\$TEST_NGINX_MATRIX_TLS_PORT) ssl;)}
                      {$1\n listen 127.0.0.1:$2 quic;}g;
        }
    }
    $block->set_value('http_config', $http . "\nadd_header X-Test-Origin-Protocol \$server_protocol always;\n");
    $block->set_value('main_config', ($block->main_config // '') .
                      "\nenv RESTY_CURL_TEST_VERSION;\nworker_shutdown_timeout 1s;\n");

    # At the same port, .2 speaks the selected protocol and .1 serves existing
    # plain HTTP fixtures for tests that explicitly open a cosocket connection.
    $config .= qq{
        # Both ends live in this worker. Bound the TLS close handshake at teardown.
        keepalive_timeout 10s;
        lingering_timeout 200ms;
        lingering_time 1s;
        listen 127.0.0.1:\$TEST_NGINX_MATRIX_DRIVER_PORT;
        listen 127.0.0.2:\$TEST_NGINX_MATRIX_DRIVER_PORT $listen;
        listen 127.0.0.2:\$TEST_NGINX_MATRIX_CLIENT_PORT $listen;
        $http2
        ssl_protocols TLSv1.3;
        ssl_certificate "\$TEST_NGINX_MATRIX_TLS/server.crt";
        ssl_certificate_key "\$TEST_NGINX_MATRIX_TLS/server.key";
        set \$matrix_port \$TEST_NGINX_MATRIX_DRIVER_PORT;
        set \$matrix_client_port \$TEST_NGINX_MATRIX_CLIENT_PORT;
        set \$matrix_ca "\$TEST_NGINX_MATRIX_TLS/ca.crt";
        location ^~ /__protocol_matrix/ {
            content_by_lua_file "$root/tests/lib/matrix_driver.lua";
        }
    };
    my $prefix = '/__protocol_matrix';
    my $backend = $block->matrix_http1_backend // '';
    if ($backend eq 'chunked') {
        $prefix .= '/__chunked_backend';
        $config .= qq{
            location ^~ /__chunked_backend/ {
                set \$matrix_http1_port \$TEST_NGINX_SERVER_PORT;
                content_by_lua_file "$root/tests/lib/chunked_backend.lua";
            }
        };
    } elsif ($backend) {
        $prefix .= '/__http1_backend';
        $config .= q{
            location ^~ /__http1_backend/ {
                proxy_http_version 1.1;
                proxy_set_header Connection "";
                proxy_hide_header X-Test-Origin-Protocol;
                proxy_pass http://127.0.0.1:$TEST_NGINX_SERVER_PORT/;
            }
        };
    }
    $block->set_value('config', $config);
    my $request = $block->request;
    $request =~ s{^(\w+\s+)/}{$1$prefix/} or die "unexpected request: $request";
    $block->set_value('request', $request);
});

1;
