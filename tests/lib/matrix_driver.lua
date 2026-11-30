-- Send the original Test::Nginx request through the public libcurl client.
local version = tonumber(os.getenv("RESTY_CURL_TEST_VERSION"))
local path = assert(ngx.var.request_uri:match("^/__protocol_matrix(/.*)$"))
local ca = assert(io.open(ngx.var.matrix_ca))
local options = {version = version, method = ngx.req.get_method(), ssl_server_ca_pem = ca:read("*a"),
                 headers = ngx.req.get_headers(), keepalive = false}
ca:close()
-- libcurl constructs the authority and framing for the new connection.
for _, name in ipairs({"host", "connection", "content-length", "transfer-encoding"}) do
    options.headers[name] = nil
end
ngx.req.read_body()
options.body = ngx.req.get_body_data()
local client = assert(require("resty.curl.http").new())
local res = assert(client:request_uri("https://127.0.0.2:" .. ngx.var.matrix_port .. path, options))
assert(res.headers["X-Test-Origin-Protocol"] == "HTTP/" .. version .. ".0", "wrong origin protocol")
ngx.status = res.status
for name, value in pairs(res.headers) do
    local lower = name:lower()
    if lower ~= "content-length" and lower ~= "transfer-encoding" and lower ~= "connection" then
        ngx.header[name] = value
    end
end
ngx.print(res.body)
