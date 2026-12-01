-- headprobe
--
-- For every request:
--   1. pick two different random servers,
--   2. probe how busy each one is: in-flight requests divided by weight,
--   3. send the request to the less busy one.
--
-- If the chosen server fails (connection refused, timeout), nginx calls
-- balance() again for the same request. The retry skips every server this
-- request has already tried, so a request never goes to the same server twice.
--
-- Passive health checks: every failure seen on a real request is counted.
-- After max_fails failures within fail_window seconds, the server is marked
-- down and gets no traffic for cooldown seconds. Then it is tried again.
-- If every server is down, they are all used anyway (better than refusing).
--
-- The in-flight counters live in a lua_shared_dict, so all nginx workers
-- see the same numbers. balance() adds 1 when a request is sent to a server,
-- release() subtracts 1 when the request is finished.

-- ngx.balancer is OpenResty's API that lets Lua choose the backend server.
local balancer = require "ngx.balancer"

local _M = { _VERSION = "0.1.0" }

-- Lets us write lb:balance() instead of _M.balance(lb).
local mt = { __index = _M }


-- Subtract 1 from a server's in-flight counter.
-- If the result would be negative (e.g. after a counter reset), put it back to 0.
local function dec_inflight(self, server)
    local v = self.dict:incr(server.key, -1, 0)
    if v and v < 0 then
        self.dict:set(server.key, 0)
    end
end


-- Record one failed attempt on a server (passive health check).
local function record_failure(self, server)
    if self.max_fails == 0 then
        return  -- health checks switched off
    end

    -- Count failures. The counter expires fail_window seconds after the first
    -- failure, so old failures stop counting.
    local fails, err = self.dict:incr(server.fail_key, 1, 0, self.fail_window)
    if not fails then
        ngx.log(ngx.ERR, "headprobe: could not count failure: ", err)
        return
    end

    if fails >= self.max_fails then
        -- add() only succeeds if the key is absent, so we log once per outage.
        -- The key expires by itself after cooldown seconds: that is the recovery.
        if self.dict:add(server.down_key, 1, self.cooldown) then
            ngx.log(ngx.WARN, "headprobe: marked down ", server.host, ":", server.port,
                    " for ", self.cooldown, "s after ", fails, " failures")
        end
        -- After the cooldown the server gets a probation period: the counter
        -- stays one below the limit, so a single new failure sends it back down.
        self.dict:set(server.fail_key, self.max_fails - 1, self.cooldown + self.fail_window)
    end
end


-- Pick the server that should get the next request.
-- `tried` is a set of servers this request has already failed on; they are skipped.
-- Returns nil when every server has been tried.
local function choose(self, tried)
    local candidates = self.servers

    -- Build the list of servers we may use: not tried yet by this request,
    -- and not marked down. If nothing is excluded we skip this work.
    if next(tried) or self.max_fails > 0 then
        local untried, up = {}, {}
        for _, s in ipairs(self.servers) do
            if not tried[s] then
                untried[#untried + 1] = s
                if not self.dict:get(s.down_key) then
                    up[#up + 1] = s
                end
            end
        end
        -- If every untried server is marked down, use them anyway.
        candidates = (#up > 0) and up or untried
    end

    local n = #candidates
    if n == 0 then
        return nil
    end

    -- only one candidate: nothing to compare
    if n == 1 then
        return candidates[1]
    end

    -- Two DIFFERENT random indexes in 1..n:
    --   i is any index; j is drawn from the other n-1 slots, and shifted
    --   up by one if it lands on or after i, so j can never equal i.
    local i = math.random(n)
    local j = math.random(n - 1)
    if j >= i then
        j = j + 1
    end
    local a, b = candidates[i], candidates[j]

    -- Probe: how busy is each one right now? (missing key means 0)
    -- Busyness = in-flight / weight, so a weight-3 server can hold 3x as many.
    local load_a = (self.dict:get(a.key) or 0) / a.weight
    local load_b = (self.dict:get(b.key) or 0) / b.weight

    -- the less busy one wins (on a tie, a wins, which is random anyway)
    if load_a <= load_b then
        return a
    end
    return b
end


-- Create a balancer object.
-- opts.dict    = name of a lua_shared_dict (stores the counters)
-- opts.servers = { {"10.0.0.1", 8080}, {"10.0.0.2", 8080, 3}, ... }
--                each entry is {host, port, weight}; weight is optional (default 1)
-- opts.name    = name of this balancer (default "default"); balancers that
--                share one dict need different names
-- opts.max_fails   = failures that mark a server down (default 3; 0 = no health checks)
-- opts.fail_window = seconds in which those failures must happen (default 10)
-- opts.cooldown    = seconds a server stays down (default 5)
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
    if type(name) ~= "string" then
        error("opts.name must be a string", 2)
    end

    local max_fails = opts.max_fails or 3
    if type(max_fails) ~= "number" or max_fails < 0 or max_fails % 1 ~= 0 then
        error("opts.max_fails must be an integer, 0 or more", 2)
    end
    local fail_window = opts.fail_window or 10
    if type(fail_window) ~= "number" or fail_window <= 0 then
        error("opts.fail_window must be a number above 0", 2)
    end
    local cooldown = opts.cooldown or 5
    if type(cooldown) ~= "number" or cooldown <= 0 then
        error("opts.cooldown must be a number above 0", 2)
    end

    local servers = {}
    for i, s in ipairs(opts.servers) do
        local host, port, weight = s[1], s[2], s[3] or 1
        if type(host) ~= "string" or host == "" then
            error("server " .. i .. ": host must be a non-empty string", 2)
        end
        if type(port) ~= "number" or port < 1 or port > 65535 or port % 1 ~= 0 then
            error("server " .. i .. ": port must be an integer from 1 to 65535", 2)
        end
        if type(weight) ~= "number" or weight <= 0 then
            error("server " .. i .. ": weight must be a number above 0", 2)
        end
        servers[i] = {
            host = host,
            port = port,
            weight = weight,
            -- the keys under which this server's data is stored in the dict:
            -- in-flight counter, recent failure counter, and the "down" flag
            key = "headprobe:" .. name .. ":inflight:" .. host .. ":" .. port,
            fail_key = "headprobe:" .. name .. ":fails:" .. host .. ":" .. port,
            down_key = "headprobe:" .. name .. ":down:" .. host .. ":" .. port,
        }
    end

    return setmetatable({
        dict = dict, servers = servers,
        max_fails = max_fails, fail_window = fail_window, cooldown = cooldown,
    }, mt)
end


-- Call from balancer_by_lua_block. nginx runs it once per attempt:
-- once for the first try, and again for every retry of the same request.
-- Returns true on success, or nil + an error message.
function _M.balance(self)
    -- ngx.ctx is a table that lives as long as the current request,
    -- so it survives from one attempt to the next.
    local ctx = ngx.ctx
    local tried = ctx.headprobe_tried

    if tried then
        -- This is a retry: the previous attempt failed.
        -- Free its in-flight slot now (release() only knows about the latest one)
        -- and count the failure against that server.
        local prev = ctx.headprobe_server
        if prev then
            dec_inflight(self, prev)
            record_failure(self, prev)
            ctx.headprobe_server = nil
        end
    else
        -- First attempt for this request.
        tried = {}
        ctx.headprobe_tried = tried

        -- By default nginx would try the (placeholder) upstream only once.
        -- Allow one extra attempt for every other server.
        if #self.servers > 1 then
            local ok, err = balancer.set_more_tries(#self.servers - 1)
            if not ok then
                ngx.log(ngx.ERR, "headprobe: set_more_tries failed: ", err)
            end
        end
    end

    local server = choose(self, tried)
    if not server then
        return nil, "all servers have been tried"
    end
    tried[server] = true

    -- this server now has one more request in flight
    local ok, err = self.dict:incr(server.key, 1, 0)
    if not ok then
        ngx.log(ngx.ERR, "headprobe: could not count request: ", err)
    end

    -- remember our choice so the next attempt or release() knows
    -- which counter to subtract from
    ctx.headprobe_server = server

    local pok, perr = balancer.set_current_peer(server.host, server.port)
    if not pok then
        -- could not use this server: undo the count
        dec_inflight(self, server)
        ctx.headprobe_server = nil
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


return _M
