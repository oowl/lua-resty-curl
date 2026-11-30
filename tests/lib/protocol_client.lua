-- Supply the matrix origin and version to the same request_uri calls and assertions.
-- With no matrix selected, the original options exercise the default transport.
local M = {}
function M.request(client, url, options)
    local version = tonumber(os.getenv("RESTY_CURL_TEST_VERSION"))
    if not version then return client:request_uri(url, options) end
    local p = {}
    for k, v in pairs(options or {}) do p[k] = v end
    p.version = version
    if url:sub(1, 7) == "http://" then
        local path = assert(url:match("^http://127%.0%.0%.1:%d+(.*)$"), url)
        url = "https://127.0.0.2:" .. ngx.var.matrix_client_port .. path
        local ca = assert(io.open(ngx.var.matrix_ca))
        p.ssl_server_ca_pem = assert(ca:read("*a"))
        ca:close()
    end
    local original_headers = p.headers
    local res, err = client:request_uri(url, p)
    assert(p.headers == original_headers, "request_uri replaced the caller's headers")
    if res then
        assert(res.http_version == version, "wrong negotiated version on " .. url)
        assert(res.headers["X-Test-Origin-Protocol"] == "HTTP/" .. version .. ".0",
               "wrong upstream protocol on " .. url)
    end
    return res, err
end
return M
