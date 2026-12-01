-- headprobe
--
-- For every request:
--   1. pick two different random servers,
--   2. probe how many requests each one is handling right now ("in-flight"),
--   3. send the request to the one with fewer.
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


-- Pick the server that should get the next request.
local function choose(self)
    local servers = self.servers
    local n = #servers

    -- only one server: nothing to compare
    if n == 1 then
        return servers[1]
    end

    -- Two DIFFERENT random indexes in 1..n:
    --   i is any index; j is drawn from the other n-1 slots, and shifted
    --   up by one if it lands on or after i, so j can never equal i.
    local i = math.random(n)
    local j = math.random(n - 1)
    if j >= i then
        j = j + 1
    end
    local a, b = servers[i], servers[j]

    -- Probe: how busy is each one right now? (missing key means 0)
    local load_a = self.dict:get(a.key) or 0
    local load_b = self.dict:get(b.key) or 0

    -- the less busy one wins (on a tie, a wins, which is random anyway)
    if load_a <= load_b then
        return a
    end
    return b
end


-- Create a balancer object.
-- opts.dict    = name of a lua_shared_dict (stores the counters)
-- opts.servers = { {"10.0.0.1", 8080}, {"10.0.0.2", 8080}, ... }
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

    local servers = {}
    for i, s in ipairs(opts.servers) do
        servers[i] = {
            host = s[1],
            port = s[2],
            -- the key under which this server's counter is stored in the dict
            key = "headprobe:inflight:" .. s[1] .. ":" .. s[2],
        }
    end

    return setmetatable({ dict = dict, servers = servers }, mt)
end


-- Call from balancer_by_lua_block. Runs once per request.
-- Returns true on success, or nil + an error message.
function _M.balance(self)
    local server = choose(self)

    -- this server now has one more request in flight
    local ok, err = self.dict:incr(server.key, 1, 0)
    if not ok then
        ngx.log(ngx.ERR, "headprobe: could not count request: ", err)
    end

    -- remember our choice so release() knows which counter to subtract from
    -- (ngx.ctx is a table that lives as long as the current request)
    ngx.ctx.headprobe_server = server

    local pok, perr = balancer.set_current_peer(server.host, server.port)
    if not pok then
        -- could not use this server: undo the count
        dec_inflight(self, server)
        ngx.ctx.headprobe_server = nil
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
