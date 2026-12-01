-- headprobe, step 1: the smallest possible balancer.
--
-- It only does one thing: for every request, pick a random server.
-- No load awareness yet. We build that in the next steps.

-- ngx.balancer is OpenResty's API that lets Lua choose the backend server.
local balancer = require "ngx.balancer"

local _M = { _VERSION = "0.0.1" }

-- Lets us write lb:balance() instead of _M.balance(lb).
local mt = { __index = _M }


-- Create a balancer object.
-- opts.servers = { {"10.0.0.1", 8080}, {"10.0.0.2", 8080}, ... }
function _M.new(opts)
    if type(opts) ~= "table" or type(opts.servers) ~= "table" or #opts.servers == 0 then
        error("opts.servers must be a non-empty list", 2)
    end

    local servers = {}
    for i, s in ipairs(opts.servers) do
        servers[i] = { host = s[1], port = s[2] }
    end

    return setmetatable({ servers = servers }, mt)
end


-- Call this from balancer_by_lua_block. It runs once per request.
-- Returns true on success, or nil + an error message.
function _M.balance(self)
    -- pick one server at random
    local server = self.servers[math.random(#self.servers)]

    -- tell nginx "send this request to this server"
    return balancer.set_current_peer(server.host, server.port)
end


return _M
