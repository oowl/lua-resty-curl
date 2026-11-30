local http = require "resty.curl.http"
local bench = require "bench.config"
local client = assert(http.new())
bench.requests = bench.requests + 1
local id = tostring(bench.requests)
local options = {
    version = bench.version,
    ssl_server_ca_pem = bench.ca,
    headers = {["X-Bench-Id"] = id},
}
local function fetch(path)
    return client:request_uri(bench.origin .. path, options)
end

local path, expected = "/small", bench.small
if ngx.var.uri == "/mixed" then
    local index = bench.requests % 20
    if index == 0 then
        client:set_timeout(10)
        local res, err = fetch("/slow")
        assert(not res and err and err:lower():find("time", 1, true), err or "expected timeout")
        bench.timeouts = bench.timeouts + 1
        client:set_timeout(5000)
    elseif index == 1 then
        local child = ngx.thread.spawn(function() return fetch("/slow") end)
        ngx.sleep(0.005)
        assert(ngx.thread.kill(child))
        bench.cancels = bench.cancels + 1
    elseif index == 2 then
        options.keepalive = false
        bench.closes = bench.closes + 1
    elseif index == 3 then
        options.method = "POST"
        options.body = bench.large
        path, expected = "/echo", bench.large
        bench.posts = bench.posts + 1
    end
end

local res = assert(fetch(path))
assert(res.status == 200, res.status)
assert(res.headers["X-Origin-Protocol"] == bench.protocol, "unexpected upstream protocol")
assert(res.headers["X-Bench-Id"] == id, "response delivered to the wrong request")
assert(res.body == expected, "unexpected response body")
ngx.print(res.body)
