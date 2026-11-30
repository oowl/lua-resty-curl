local http = require "resty.curl.http"
local request = require("protocol_client").request
local c = assert(http.new())
local port = tonumber(ngx.var.server_port)
local base = "http://127.0.0.1:" .. port
local function get(path, params)
    local res, err = request(c, base .. path, params)
    assert(res, err)
    assert(res.status == 200, res.status)
    return res
end

-- Both handlers must be in flight before either can finish, on this same worker.
local function overlap(id)
    local res = get("/barrier?id=" .. id)
    assert(res.body == id)
end
local t1 = ngx.thread.spawn(overlap, "first")
local t2 = ngx.thread.spawn(overlap, "second")
assert(ngx.thread.wait(t1))
assert(ngx.thread.wait(t2))

local res = get("/echo?ignored=1", {
    query = { q = "a b" }, method = "POST", headers = { ["X-Test"] = "sample" },
    body = { "a", "\0b" },
})
assert(res.body == "sample:a b:a\0b")
assert(table.concat(res.headers["x-Repeat"], ",") == "alpha,beta")

local first = get("/connection")
local second = get("/connection", { keepalive = false })
assert(first.body == second.body)
assert(get("/connection").body ~= second.body)
assert(get("/connection", { method = "HEAD" }).body == "")
local missing = assert(request(c, base .. "/missing"))
assert(missing.status == 404)
assert(not request(c, base, { headers = { X = "a\r\nb" } }))

local slow = assert(http.new())
slow:set_timeout(40)
local timeout, err = request(slow, base .. "/slow")
assert(not timeout and err, "expected timeout")
local semaphore = require "ngx.semaphore"
package.loaded.started = assert(semaphore.new())
package.loaded.cancelled = assert(semaphore.new())
local child = ngx.thread.spawn(function() get("/cancel") end)
assert(package.loaded.started:wait(1))
assert(ngx.thread.kill(child))
assert(package.loaded.cancelled:wait(1))
local large, limit_err = request(c, base .. "/large")
assert(not large and limit_err == "response body exceeds 8 MiB", limit_err)
assert(get("/connection"))

local opts = { scheme = "http", host = "127.0.0.1", port = port }
assert(c:connect(opts))
local pipeline = assert(c:request_pipeline({ {path = "/a"}, {path = "/b"} }))
for i, path in ipairs({"/a", "/b"}) do
    assert(pipeline[i].status == 200)
    assert(pipeline[i]:read_body() == path)
end
assert(c:set_keepalive())
local next_client = assert(http.new())
assert(next_client:connect(opts))
assert(next_client:get_reused_times() > 0)
local streamed = assert(next_client:request({path = "/a"}))
assert(streamed.body_reader(1) == "/")
assert(streamed.body_reader(1) == "a")
assert(next_client:close())
next_client:set_timeouts(1000, 1000, 1000)
assert(assert(next_client:request_uri(base .. "/b")).body == "/b")

local function pem(name)
    local f = assert(io.open(ngx.config.prefix() .. name))
    local s = f:read("*a")
    f:close()
    return s
end
local secure = "https://127.0.0.1:" .. ngx.var.tls_port .. "/secure"
assert(not request(c, secure))
local tls = { ssl_server_ca_pem = pem("cert.pem"), ssl_client_cert_pem = pem("cert.pem"),
              ssl_client_priv_key_pem = pem("key.pem") }
assert(assert(request(c, secure, tls)).body == "SUCCESS")
local anonymous = request(c, secure, { ssl_server_ca_pem = tls.ssl_server_ca_pem })
assert(not anonymous or anonymous.status ~= 200)

local session = assert(http.new())
assert(session:connect({ scheme = "https", host = "127.0.0.1", port = tonumber(ngx.var.tls_port),
    ssl_server_name = "localhost", ssl_client_cert_pem = tls.ssl_client_cert_pem,
    ssl_client_priv_key_pem = tls.ssl_client_priv_key_pem }))
local authenticated = assert(session:request({ path = "/secure" }))
assert(authenticated:read_body() == "SUCCESS")
assert(session:set_keepalive())
ngx.print("ok")
