# lua-resty-curl

lua-resty-curl 是 OpenResty 的异步 libcurl HTTP 客户端。Lua 入口是 `require "resty.curl.http"`。常用的 `request_uri()` 走原生动态模块，每个 worker 持有一个 libcurl multi handle。libcurl 的 socket 回调更新 Nginx 的读写事件，timer 回调设置一次性定时器。请求等待期间，ngx_lua 挂起调用协程。传输完成后，模块通过 Nginx posted event 恢复对应协程。杀掉等待中的轻线程会移除 easy handle，并释放响应缓冲区。

接口参考了 [lua-resty-http-fast 的公开手册](https://doc.openresty.com/en/xray/priv-libs/manual/lua-resty-http-fast/)。此实现使用系统 libcurl、OpenResty 和开源 lua-resty-http。

## 构建与加载

已验证的环境为 Linux epoll、OpenResty 1.27.1.2、lua-resty-http 0.17.1 和 libcurl 7.81.0（OpenSSL 后端）。构建需要编译器、OpenSSL 开发头文件和支持异步 DNS 的 libcurl 7.77 或更新版本。Lua 包路径中需要能加载 `resty.http`。使用 PEM 客户端证书的显式连接还会用到 OpenResty 自带的 `ngx.ssl` 和 `resty.sha256`。

从匹配目标二进制的 OpenResty 源码包构建模块。模块使用 ngx_lua 的协程清理钩子，因此需要匹配 ngx_lua 源码、构建选项和 Nginx ABI。可用 `openresty -V` 核对目标参数。以下命令使用本次验证环境的选项；先在模块目录记录路径，再进入 OpenResty 源码目录。

```sh
module_dir="$PWD"
cd /path/to/openresty-1.27.1.2
./configure --with-luajit=/usr/local/openresty/luajit \
  --with-stream --with-stream_ssl_module --with-stream_ssl_preread_module \
  --with-http_ssl_module --with-cc-opt='-O2 -DNGX_LUA_USE_ASSERT -g' \
  --add-dynamic-module="$module_dir"
make -C build/nginx-1.27.1 modules
```

编译产物位于 `build/nginx-1.27.1/objs/ngx_http_resty_curl_module.so`。把以下两个路径换为本机的绝对路径。`load_module` 放在主配置最前面，应用可在 Lua 中逐次指定目标 URI。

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

## 接口与行为

| 调用 | 行为 |
| --- | --- |
| `request_uri(uri, options)` | 默认使用 libcurl。支持 HTTP/1.0、HTTP/1.1、HTTPS、method、path、query、重复请求头和二进制字符串请求体。数字、布尔值请求体会转换为字符串，字符串和数字组成的数组会按序拼接。返回含 `status`、`headers`、`body` 的表。响应头可按大小写不敏感的名称查找，重复值保留为数组。传输失败返回 `nil, err`，上游 4xx/5xx 作为正常 HTTP 响应返回。 |
| `set_timeout(ms)` | 原生单次请求使用总时限，默认 60000 ms。显式连接使用 cosocket 操作超时。 |
| `set_timeouts(connect, send, read)` | 选用 cosocket 的分阶段超时，同样适用于随后发起的单次请求。调用 `set_timeout` 可恢复单超时模式。 |
| `connect(options)`、`request(params)` | 使用 lua-resty-http 的真实 cosocket 连接。连接错误在 `connect` 返回。响应可用 `res:read_body()` 或 `res.body_reader(size)` 读取。 |
| `request_pipeline(requests)` | 在已建立的 HTTP/1.1 连接上顺序发送一批请求，按序读取各响应及其 body。 |
| `set_keepalive(...)`、`get_reused_times()`、`close()` | 操作显式连接。原生单次请求在 worker 的 libcurl 连接缓存中复用连接，`keepalive = false` 在本次传输结束后关闭连接。 |
| `parse_uri(...)`、`get_client_body_reader(...)` | 使用 lua-resty-http 的 URI 解析和下游请求体读取器。 |
| `set_proxy_options(opts)`、`get_proxy_uri(scheme, host)` | 配置或查询实例的代理。配置代理后，`request_uri` 使用 cosocket，并沿用代理认证和 `no_proxy` 设置。 |

显式连接也支持 lua-resty-http 的旧式 `connect(host, port)` 和 Unix socket 调用。`proxy_request()` 和 `proxy_response()` 可在显式连接上转发下游请求和上游响应。

原生路径缓冲整个响应，每次传输的 body 上限为 8 MiB，响应头累计上限为 128 KiB，超限返回错误。需要流式响应时，使用 `connect`、`request`、`body_reader`。单次请求使用迭代器请求体、显式池参数、分阶段超时、代理、指定 SNI 或 SSL 会话时，客户端为该请求创建独立的 cosocket。

HTTPS 默认校验证书。原生路径使用 libcurl 的默认信任库，也支持 `ssl_server_ca_pem`。cosocket 路径使用 Nginx 的 `lua_ssl_trusted_certificate`，传入逐请求 CA 会返回错误。两条路径均支持配对的 `ssl_client_cert_pem` 和 `ssl_client_priv_key_pem` 做直连 mTLS。指定主机名时，原生路径使用 libcurl 的异步 DNS，cosocket 路径使用 Nginx 的 `resolver`。这两套连接池独立。

## 验证

### Test::Nginx

从本仓库根目录运行，指定配套的 OpenResty 二进制和上面编译出的动态模块。测试需要 OpenResty 的 echo、ngx_lua、HTTP SSL 模块，Lua 包路径中的 `lua-resty-http 0.17.1`，以及 Perl 的 `Test::Nginx`（本项目使用 0.30）、`prove` 和 `openssl` 命令行。Perl 测试框架可用 `cpanm Test::Nginx` 安装。

```sh
export TEST_NGINX_BINARY=/path/to/openresty
export TEST_NGINX_LOAD_MODULES=/path/to/ngx_http_resty_curl_module.so
prove -r t
```

默认主测试端口为 1984，可通过 `TEST_NGINX_SERVER_PORT` 指定空闲端口。测试使用本机上游、临时 TLS 证书和 Unix socket。仅运行上游兼容测试可用 `prove t/upstream/*.t`，定位单项失败可用 `prove -v t/upstream/07-keepalive.t`。

`t/upstream/` 移植自 [lua-resty-http v0.17.1 的测试目录](https://github.com/ledgetech/lua-resty-http/tree/v0.17.1/t)，保留了 20 个测试文件和 102 个原始场景，授权见该目录的 `LICENSE`。HTTP 客户端调用使用 `resty.curl.http`，响应头工具的单元测试直接使用双方共用的 `resty.http_headers`。Host 测试改为检查本机上游收到的请求头，默认端口用例只重定向 TCP 拨号。TLS 测试即时签发证书，并启用了上游原先跳过的两个 mTLS 场景。

涉及 cosocket 解析器错误原文、分阶段读取超时或跨调用复用同一个 cosocket 池的用例，显式选择对应的传输模式。`t/http-client.t` 单独验证 libcurl 路径的错误处理、连接复用、并发、取消、响应大小限制，以及两套连接池的隔离。

### Python 集成测试

在模块目录运行以下命令。测试使用本机临时端口和临时证书，需要 Python 3 和 openssl 命令行。

```sh
python3 tests/integration.py /path/to/ngx_http_resty_curl_module.so --nginx /path/to/openresty
```

一个 OpenResty worker 同时充当客户端和上游。两个上游 handler 必须同时到场才允许返回。测试还检查响应隔离、二进制 POST、重复响应头、超时、取消传播、响应大小上限、keepalive、pipeline、分块读取和双向 TLS。
