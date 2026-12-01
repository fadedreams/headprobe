# headprobe

A load balancer for OpenResty `balancer_by_lua*`, based on the
"power of two choices" algorithm.

For each request it picks two different random servers, probes how busy each
one is right now, and sends the request to the less busy one. If that server
fails, the request is retried on a server it has not tried yet.

## Quick example

```nginx
http {
    lua_shared_dict headprobe 1m;

    init_by_lua_block {
        local headprobe = require "resty.headprobe"
        lb = headprobe.new{
            dict    = "headprobe",
            servers = { {"10.0.0.1", 8080}, {"10.0.0.2", 8080}, {"10.0.0.3", 8080} },
        }
    }

    upstream backend {
        server 0.0.0.1;   # placeholder, never contacted
        balancer_by_lua_block {
            local ok, err = lb:balance()
            if not ok then ngx.log(ngx.ERR, err); return ngx.exit(502) end
        }
    }

    server {
        listen 80;
        proxy_connect_timeout 1s;
        proxy_next_upstream error timeout;

        location / {
            proxy_pass http://backend;
            log_by_lua_block { lb:release() }   -- required: frees the in-flight slot
        }
    }
}
```

## Options

`headprobe.new(opts)`:

| option | default | meaning |
|---|---|---|
| `dict` | required | name of a `lua_shared_dict` that stores the counters |
| `servers` | required | `{ {host, port, weight?}, ... }` (host must be an IP address) |
| `name` | `"default"` | name for this balancer. Balancers sharing a dict need different names |

`weight` defaults to 1. A server with weight 3 receives about 3 times the
traffic of a server with weight 1:

```lua
servers = { {"10.0.0.1", 8080, 3}, {"10.0.0.2", 8080, 1} }
```

## Retries

When a server cannot be reached, nginx asks headprobe for another server and
headprobe picks one the request has not tried yet. A request tries each server
at most once. When every server has failed, `balance()` returns `nil, err` and
your config decides the response (the example above sends 502).

What counts as a failure is set by nginx, not by headprobe:

* `proxy_next_upstream error timeout;` retries on connection errors and timeouts.
  This is nginx's default.
* `proxy_connect_timeout` sets how long to wait before a server counts as dead.
* nginx does not retry `POST`, `LOCK` and `PATCH` requests unless you add
  `non_idempotent` to `proxy_next_upstream`. Only add it when repeating the
  request is safe.

A dead server still receives its share of first attempts, and each one costs a
failed connection before the retry. Passive health checks will fix that.

## Status

Work in progress. Implemented so far: two-choice selection using in-flight
counters, weights, and retries that skip servers already tried.

## Run the tests

```
sudo apt install nginx libnginx-mod-http-lua lua-resty-core lua-resty-lrucache lua-cjson apache2-utils curl python3
cd test && ./run.sh
```
