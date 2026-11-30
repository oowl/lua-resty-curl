-- Re-encode DATA as HTTP/1 chunks for the upstream case that inspects chunk framing.
ngx.req.read_body()
local body = assert(ngx.req.get_body_data())
local path = assert(ngx.var.request_uri:match("^/__chunked_backend(/.*)$"))
local c = assert(require("resty.curl.http").new())
local res = assert(c:request_uri("http://127.0.0.1:" .. ngx.var.matrix_http1_port .. path, {
    method = ngx.req.get_method(),
    headers = {["Transfer-Encoding"] = "chunked"},
    body = coroutine.wrap(function()
        coroutine.yield(("%x\r\n"):format(#body) .. body .. "\r\n")
        coroutine.yield("0\r\n\r\n")
    end),
}))
ngx.status = res.status
ngx.print(res.body)
