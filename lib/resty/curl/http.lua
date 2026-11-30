local http = require "resty.http"
local response_headers = require "resty.http_headers"
local perform = require "resty.curl.native"

local client = {
    debug = http.debug,
    transfer_encoding_is_chunked = http.transfer_encoding_is_chunked,
}
client.__index = function(self, name)
    -- Expose live cosocket state (e.g. sock and keepalive) on the wrapper.
    return client[name] or rawget(self.session, name)
end
local expects_body = { POST = true, PUT = true, PATCH = true }
local default_body_limit = 8 * 1024 * 1024

local function token(value)
    return type(value) == "string" and value:match("^[%w!#$%%&'*+.^_`|~-]+$")
end

local function header_lines(headers, empty_entity)
    local lines = {}
    for name, value in pairs(headers or {}) do
        if not token(name) then
            return nil, "invalid HTTP header name"
        end
        local lower = name:lower()
        if lower == "content-length" or lower == "transfer-encoding" then
            empty_entity = false
        end
        local values = type(value) == "table" and value or { value }
        for _, v in ipairs(values) do
            if type(v) == "number" then v = tostring(v) end
            if type(v) ~= "string" or v:find("[%z\r\n]") then
                return nil, "invalid value for header " .. name
            end
            -- libcurl spells an explicitly empty header "Name;".
            lines[#lines + 1] = v == "" and name .. ";" or name .. ": " .. v
        end
    end
    if empty_entity then lines[#lines + 1] = "Content-Length: 0" end
    return lines
end

local function decode_headers(raw)
    local headers = response_headers.new()
    for line in raw:gmatch("([^\r\n]+)") do
        if line:match("^HTTP/%d") then
            -- Discard an informational response when the final block starts.
            headers = response_headers.new()
        else
            local name, value = line:match("^([^:]+):[ \t]*(.-)[ \t]*$")
            if name then
                local old = headers[name]
                if type(old) == "table" then
                    old[#old + 1] = value
                elseif old then
                    headers[name] = { old, value }
                else
                    headers[name] = value
                end
            end
        end
    end
    return headers
end

-- lua-resty-http 0.17.1 parses the status line but drops its HTTP version.
-- Observe that line on this socket only, including the final status after 100.
local function with_http_version(sock, read, ...)
    local version
    local receive, override = sock.receive, rawget(sock, "receive")
    sock.receive = function(s, pattern)
        local line, err, partial = receive(s, pattern)
        if line and pattern == "*l" then
            local v, code = line:match("^HTTP/(%d%.%d) (%d%d%d)")
            if v then
                version = tonumber(v)
                if code ~= "100" then s.receive = override end
            end
        end
        return line, err, partial
    end
    local ok, res, err = pcall(read, ...)
    sock.receive = override
    if not ok then error(res, 0) end
    return res, err, version
end

local function read_response(session, params)
    local res, err, version = with_http_version(session.sock, http.read_response, session, params)
    if res then res.http_version = version end
    return res, err
end

function client.new()
    local socket, err = http.new()
    if not socket then return nil, err end
    socket.read_response = read_response
    return setmetatable({ session = socket, timeout = 60000 }, client)
end

function client:set_timeout(ms)
    if not self.session then return nil, "not initialized" end
    if type(ms) ~= "number" or ms < 1 or ms > 2147483647 or ms ~= math.floor(ms) then
        return nil, "timeout must be a positive integer in milliseconds"
    end
    self.timeout = ms
    self.timeouts = nil
    return self.session:set_timeout(ms)
end

function client:set_timeouts(connect, send, read)
    if not self.session then return nil, "not initialized" end
    local result, err = self.session:set_timeouts(connect, send, read)
    if not err then self.timeouts = { connect, send, read } end
    return result, err
end

local function connect_session(socket, options, ...)
    if type(options) ~= "table" then return http.connect(socket, options, ...) end
    if options.ssl_server_ca_pem then
        return nil, "use lua_ssl_trusted_certificate for cosocket connections"
    end
    local opts = {}
    for k, v in pairs(options) do opts[k] = v end
    if opts.scheme == "https" then opts.ssl_server_name = opts.ssl_server_name or opts.host end
    local cert, key = opts.ssl_client_cert_pem, opts.ssl_client_priv_key_pem
    if cert or key then
        if type(cert) ~= "string" or type(key) ~= "string" then
            return nil, "expected both a PEM client certificate and a private key"
        end
        if opts.scheme ~= "https" or opts.proxy_opts or socket.proxy_opts then
            return nil, "cosocket client certificates require a direct HTTPS connection"
        end
        local ssl = require "ngx.ssl"
        local err
        opts.ssl_client_cert, err = ssl.parse_pem_cert(cert)
        if not opts.ssl_client_cert then return nil, err end
        opts.ssl_client_priv_key, err = ssl.parse_pem_priv_key(key)
        if not opts.ssl_client_priv_key then return nil, err end
        -- lua-resty-http 0.17.1 does not include the mTLS identity in its
        -- default pool name. Bind the pool to the peer, policy and credentials.
        local hash = require("resty.sha256"):new()
        if not hash then return nil, "failed to initialize SHA-256" end
        for _, item in ipairs({ opts.pool or "", opts.host, opts.port or 443,
            opts.ssl_server_name, tostring(opts.ssl_verify ~= false), cert, key }) do
            local value = tostring(item)
            if not hash:update(#value .. ":" .. value) then return nil, "failed to hash TLS identity" end
        end
        local digest = hash:final()
        if not digest then return nil, "failed to hash TLS identity" end
        opts.pool = "resty.curl.http:mtls:" .. require("resty.string").to_hex(digest)
    end
    return http.connect(socket, opts)
end

function client:connect(options, ...)
    return connect_session(self.session or http, options, ...)
end

function client:request_pipeline(...)
    local session = self.session or http
    local responses, err = session:request_pipeline(...)
    if not responses then return nil, err end
    -- Upstream reads each pipelined response on its first field access.
    for _, res in ipairs(responses) do
        local mt = getmetatable(res)
        local read = mt.__index
        mt.__index = function(t, k)
            local value, _, version = with_http_version(session.sock, read, t, k)
            t.http_version = version
            mt.__index = read
            if k == "http_version" then return version end
            return value
        end
    end
    return responses
end

for _, name in ipairs({ "request", "set_keepalive", "get_reused_times",
                        "close", "parse_uri", "get_client_body_reader", "set_proxy_options",
                        "get_proxy_uri", "proxy_request", "proxy_response" }) do
    client[name] = function(self, ...)
        local session = self.session or http
        return session[name](session, ...)
    end
end

local function read_limited_body(res, limit, sock)
    local chunks, size = {}, 0
    -- Read an EOF-framed response in bounded pieces and distinguish a normal
    -- close from a timeout. The upstream buffered reader uses receive("*a").
    local until_close = res.has_body and not tonumber(res.headers["Content-Length"])
        and not (res.http_version == 1.1 and http.transfer_encoding_is_chunked(res.headers))
    while true do
        local count = math.min(65536, limit - size + 1)
        local chunk, err
        if until_close then
            chunk, err = sock:receiveany(count)
            if err == "closed" then
                res.body_reader = function() return nil end
                break
            end
        else
            chunk, err = res.body_reader(count)
        end
        if err then return nil, err end
        if not chunk then break end
        size = size + #chunk
        if size > limit then
            if limit == default_body_limit then return nil, "response body exceeds 8 MiB" end
            return nil, ("response body exceeds %d bytes"):format(limit)
        end
        chunks[#chunks + 1] = chunk
    end
    return table.concat(chunks)
end

function client:request_uri(uri, p)
    if not self.session then return nil, "not initialized" end
    p = p or {}
    local version = tonumber(p.version or 1.1)
    local limit = p.max_response_body_size
    if limit == nil then limit = default_body_limit end
    -- LuaJIT caps individual strings at 0x7fffff00 bytes.
    if type(limit) ~= "number" or limit < 0 or limit > 0x7fffff00 or limit ~= math.floor(limit) then
        return nil, "invalid max_response_body_size"
    end
    if p.collect_info ~= nil and type(p.collect_info) ~= "boolean" then
        return nil, "collect_info must be a boolean"
    end
    -- These options have socket-specific semantics. Use a separate cosocket so
    -- a one-shot request cannot disturb an explicit connection on this object.
    if self.timeouts or type(p.body) == "function" or p.pool or p.pool_size
        or p.backlog or p.keepalive_pool or p.keepalive_timeout
        or p.ssl_reused_session ~= nil or p.ssl_server_name or p.proxy_opts or self.proxy_opts
    then
        if version == 2 or version == 3 then
            return nil, "HTTP/2 and HTTP/3 require the native transport"
        end
        if p.collect_info then return nil, "collect_info requires the native transport" end
        local socket, err = http.new()
        if not socket then return nil, err end
        if self.timeouts then
            socket:set_timeouts(unpack(self.timeouts))
        else
            socket:set_timeout(self.timeout)
        end
        if self.proxy_opts then socket:set_proxy_options(self.proxy_opts) end
        socket.connect = connect_session
        socket.read_response = function(session, params)
            local res, err = read_response(session, params)
            if res then
                local read_body = res.read_body
                res.read_body = function(r)
                    r.read_body = read_body
                    return read_limited_body(r, limit, session.sock)
                end
            end
            return res, err
        end
        return socket:request_uri(uri, p)
    end

    if type(uri) ~= "string" or uri:find("[%z\r\n]") then
        return nil, "invalid HTTP URI"
    end
    local parts, err = self:parse_uri(uri, false)
    if not parts then return nil, err end
    local scheme, host, port, path, query = unpack(parts)
    if scheme ~= "http" and scheme ~= "https" then return nil, "invalid scheme" end
    if version == 3 and scheme ~= "https" then return nil, "HTTP/3 requires HTTPS" end
    if version ~= 1 and version ~= 1.1 and version ~= 2 and version ~= 3 then
        return nil, "expected HTTP/1.0, HTTP/1.1, HTTP/2 or HTTP/3"
    end
    path = p.path or path
    if path == "" then path = "/" end
    if type(path) ~= "string" or path:sub(1, 1) ~= "/" then return nil, "invalid path" end
    query = p.query or query
    if type(query) == "table" then query = ngx.encode_args(query) end
    local url = scheme .. "://" .. host .. ":" .. port .. path
    if query and query ~= "" then
        if type(query) ~= "string" then return nil, "invalid query" end
        url = url .. (query:sub(1, 1) == "?" and query or "?" .. query)
    end
    if url:find("[%z\r\n]") then return nil, "invalid HTTP URI" end

    local method = p.method or "GET"
    if not token(method) then return nil, "invalid HTTP method" end
    if (p.ssl_client_cert_pem == nil) ~= (p.ssl_client_priv_key_pem == nil) then
        return nil, "client certificate and private key must be supplied together"
    end
    for _, key in ipairs({ "ssl_server_ca_pem", "ssl_client_cert_pem", "ssl_client_priv_key_pem" }) do
        if p[key] ~= nil and type(p[key]) ~= "string" then return nil, key .. " must be a string" end
    end
    local headers
    headers, err = header_lines(p.headers, p.body == nil and expects_body[method:upper()])
    if not headers then return nil, err end
    local body = p.body
    if type(body) == "table" then body = table.concat(body) end
    if type(body) == "number" or type(body) == "boolean" then body = tostring(body) end
    if body ~= nil and type(body) ~= "string" then return nil, "invalid request body" end

    local status, raw, data, negotiated, info = perform(url, method, headers, body, self.timeout, version,
        p.keepalive ~= false, p.ssl_verify ~= false, p.ssl_server_ca_pem,
        p.ssl_client_cert_pem, p.ssl_client_priv_key_pem, limit, p.collect_info)
    if not status then return nil, raw end
    return { status = status, headers = decode_headers(raw), body = data, http_version = negotiated, info = info }
end

return client
