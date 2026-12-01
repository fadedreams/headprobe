-- headprobe
--
-- A load balancer for OpenResty (balancer_by_lua*), based on the
-- "power of two choices" algorithm.
--
-- For every request:
--   1. take the servers that have not been tried yet and are not marked down,
--   2. pick two different random ones,
--   3. probe how busy each is (in-flight requests divided by weight),
--   4. send the request to the less busy one.
--
-- If a server fails, nginx calls balance() again for the same request and
-- headprobe picks a server that this request has not tried yet. Failures are
-- counted, and a server that keeps failing is marked down for a while.
--
-- All counters live in a lua_shared_dict, so every nginx worker sees them.

-- ngx.balancer is OpenResty's API that lets Lua choose the backend server.
local balancer = require "ngx.balancer"

local _M = { _VERSION = "0.1.0" }

-- Lets us write lb:balance() instead of _M.balance(lb).
local mt = { __index = _M }


-- Subtract 1 from a server's in-flight counter.
-- If the result would be negative (for example after reset()), put it back to 0.
local function dec_inflight(self, server)
    local v = self.dict:incr(server.inflight_key, -1, 0)
    if v and v < 0 then
        self.dict:set(server.inflight_key, 0)
    end
end


-- Mark a server down for `cooldown` seconds.
local function mark_down(self, server, why)
    local dict = self.dict
    -- add() only succeeds for the first caller, so only one worker logs
    local added = dict:add(server.down_key, 1, self.cooldown)
    dict:delete(server.fail_key)
    if added then
        -- probation: for fail_window seconds after the cooldown ends,
        -- one more failure sends the server straight back down
        dict:set(server.probe_key, 1, self.cooldown + self.fail_window)
        ngx.log(ngx.WARN, "headprobe: marked down ", server.id,
                " for ", self.cooldown, "s (", why, ")")
    end
end


-- Count one failed attempt against a server.
local function record_failure(self, server)
    if self.max_fails == 0 then
        return                              -- health checks are switched off
    end
    local dict = self.dict
    if dict:get(server.down_key) then
        return                              -- already down
    end
    if dict:get(server.probe_key) then
        return mark_down(self, server, "failed again on probation")
    end
    -- the counter expires fail_window seconds after the first failure
    local n, err = dict:incr(server.fail_key, 1, 0, self.fail_window)
    if not n then
        ngx.log(ngx.ERR, "headprobe: could not count failure: ", err)
        return
    end
    if n >= self.max_fails then
        mark_down(self, server, n .. " failures in " .. self.fail_window .. "s")
    end
end


-- Pick the server for the next attempt, or nil if every server was tried.
-- `tried` is a table { [server.id] = true } for this request.
local function choose(self, tried)
    local dict = self.dict
    local servers = self.servers

    local untried, healthy = {}, {}
    for i = 1, #servers do
        local s = servers[i]
        if not tried[s.id] then
            untried[#untried + 1] = s
            if not dict:get(s.down_key) then
                healthy[#healthy + 1] = s
            end
        end
    end

    -- If every untried server is marked down, use them anyway.
    local cands = healthy
    if #cands == 0 then
        cands = untried
    end

    local n = #cands
    if n == 0 then
        return nil
    end
    if n == 1 then
        return cands[1]
    end

    -- Two DIFFERENT random indexes in 1..n:
    --   i is any index; j is drawn from the other n-1 slots, and shifted
    --   up by one if it lands on or after i, so j can never equal i.
    local i = math.random(n)
    local j = math.random(n - 1)
    if j >= i then
        j = j + 1
    end
    local a, b = cands[i], cands[j]

    -- Probe: how busy is each one? (missing key means 0)
    local load_a = (dict:get(a.inflight_key) or 0) / a.weight
    local load_b = (dict:get(b.inflight_key) or 0) / b.weight

    if load_a <= load_b then
        return a
    end
    return b
end


-- Option checks for new().
local function is_int(v, min)
    return type(v) == "number" and v % 1 == 0 and v >= min
end


-- Create a balancer object.
--
-- opts.dict        name of a lua_shared_dict (required)
-- opts.servers     { {host, port, weight?}, ... } (required, host is an IP)
-- opts.name        name of this balancer, default "default". Balancers that
--                  share a dict need different names.
-- opts.max_fails   failures that mark a server down, default 3, 0 = off
-- opts.fail_window seconds in which those failures must happen, default 10
-- opts.cooldown    seconds a server stays down, default 5
function _M.new(opts)
    if type(opts) ~= "table" then
        error("opts must be a table", 2)
    end
    if type(opts.dict) ~= "string" then
        error("opts.dict must be the name of a lua_shared_dict", 2)
    end
    local dict = ngx.shared[opts.dict]
    if not dict then
        error("lua_shared_dict '" .. opts.dict .. "' not found", 2)
    end
    if type(opts.servers) ~= "table" or #opts.servers == 0 then
        error("opts.servers must be a non-empty list", 2)
    end

    local name = opts.name or "default"
    if type(name) ~= "string" or name == "" then
        error("opts.name must be a non-empty string", 2)
    end

    local max_fails = opts.max_fails
    if max_fails == nil then max_fails = 3 end
    if not is_int(max_fails, 0) then
        error("opts.max_fails must be an integer >= 0", 2)
    end

    local fail_window = opts.fail_window or 10
    if type(fail_window) ~= "number" or fail_window <= 0 then
        error("opts.fail_window must be a number > 0", 2)
    end

    local cooldown = opts.cooldown or 5
    if type(cooldown) ~= "number" or cooldown <= 0 then
        error("opts.cooldown must be a number > 0", 2)
    end

    local prefix = "headprobe:" .. name .. ":"
    local servers = {}
    for i, s in ipairs(opts.servers) do
        if type(s) ~= "table" then
            error("opts.servers[" .. i .. "] must be {host, port, weight?}", 2)
        end
        local host, port, weight = s[1], s[2], s[3]
        if weight == nil then weight = 1 end
        if type(host) ~= "string" or host == "" then
            error("opts.servers[" .. i .. "]: host must be a non-empty string", 2)
        end
        if not is_int(port, 1) or port > 65535 then
            error("opts.servers[" .. i .. "]: port must be 1..65535", 2)
        end
        if type(weight) ~= "number" or weight <= 0 then
            error("opts.servers[" .. i .. "]: weight must be a number > 0", 2)
        end

        local id = host .. ":" .. port
        servers[i] = {
            host = host,
            port = port,
            weight = weight,
            id = id,
            -- keys under which this server's state is stored in the dict
            inflight_key = prefix .. "inflight:" .. id,
            fail_key     = prefix .. "fails:" .. id,
            down_key     = prefix .. "down:" .. id,
            probe_key    = prefix .. "probation:" .. id,
        }
    end

    return setmetatable({
        dict = dict,
        servers = servers,
        name = name,
        max_fails = max_fails,
        fail_window = fail_window,
        cooldown = cooldown,
    }, mt)
end


-- Call from balancer_by_lua_block. Runs once per attempt: first for the
-- request itself, and again each time nginx retries after a failure.
-- Returns true, or nil + an error message.
function _M.balance(self)
    local ctx = ngx.ctx

    local tried = ctx.headprobe_tried
    if not tried then
        -- first attempt of this request: let nginx retry on every other server
        tried = {}
        ctx.headprobe_tried = tried
        local n = #self.servers
        if n > 1 then
            local ok, err = balancer.set_more_tries(n - 1)
            if not ok then
                ngx.log(ngx.ERR, "headprobe: set_more_tries failed: ", err)
            end
        end
    end

    -- We are called again only after a failure. Free the failed attempt's
    -- in-flight slot and count the failure against that server.
    local prev = ctx.headprobe_server
    if prev then
        ctx.headprobe_server = nil
        dec_inflight(self, prev)
        record_failure(self, prev)
    end

    local server = choose(self, tried)
    if not server then
        return nil, "all servers have been tried"
    end
    tried[server.id] = true

    -- this server now has one more request in flight
    local ok, err = self.dict:incr(server.inflight_key, 1, 0)
    if not ok then
        ngx.log(ngx.ERR, "headprobe: could not count request: ", err)
    end

    -- remember our choice so release() and the next attempt know about it
    -- (ngx.ctx is a table that lives as long as the current request)
    ctx.headprobe_server = server

    local pok, perr = balancer.set_current_peer(server.host, server.port)
    if not pok then
        -- could not use this server: undo the count
        ctx.headprobe_server = nil
        dec_inflight(self, server)
        return nil, perr
    end

    return true
end


-- Call from log_by_lua_block. Runs when the request is finished
-- (success, error or client disconnect).
function _M.release(self)
    local server = ngx.ctx.headprobe_server
    if not server then
        return
    end
    ngx.ctx.headprobe_server = nil
    dec_inflight(self, server)
end


-- A snapshot of this balancer's state, for debugging and monitoring:
--   { name = "...", servers = {
--       { host, port, weight, inflight, fails, down, down_for }, ... } }
-- down_for is the number of seconds left until the server is tried again.
function _M.stats(self)
    local dict = self.dict
    local out = { name = self.name, servers = {} }
    for i, s in ipairs(self.servers) do
        local ttl = dict:ttl(s.down_key)        -- nil when the key is absent
        out.servers[i] = {
            host = s.host,
            port = s.port,
            weight = s.weight,
            inflight = dict:get(s.inflight_key) or 0,
            fails = dict:get(s.fail_key) or 0,
            down = ttl ~= nil,
            down_for = ttl and math.ceil(ttl) or 0,
        }
    end
    return out
end


-- Forget everything about this balancer's servers: in-flight counts,
-- failure counts, down marks and probation. Requests that are running
-- when you call it finish normally (counters never go below 0).
function _M.reset(self)
    local dict = self.dict
    for _, s in ipairs(self.servers) do
        dict:delete(s.inflight_key)
        dict:delete(s.fail_key)
        dict:delete(s.down_key)
        dict:delete(s.probe_key)
    end
    return true
end


return _M
