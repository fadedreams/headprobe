# lua-resty-headprobe

A load balancer for OpenResty `balancer_by_lua*`, based on the
"power of two choices" algorithm.

For each request it picks two different random servers, probes how busy each
one is right now, and sends the request to the less busy one. If that server
fails, the request is retried on a server it has not tried yet, and servers
that keep failing are taken out of rotation for a while.

The Lua module name is `resty.headprobe`: `require "resty.headprobe"`.

## Features

* Two-choice selection using live in-flight counters, so slow servers get fewer requests
* Weights
* Retries that skip servers the request has already tried
* Passive health checks (no probe requests, it watches real traffic)
* `stats()` and `reset()` for seeing and clearing the state while it runs

## Requirements

* OpenResty, or nginx with lua-nginx-module 0.10.12 or newer (Debian 13 and Ubuntu 24.04 have it)
* `lua-resty-core` and `lua-resty-lrucache`
* A `lua_shared_dict` to hold the counters

OpenResty already includes `lua-resty-core`, `lua-resty-lrucache` and
`lua-cjson`, so nothing else is needed there. With a distribution's nginx you
must install them separately (see "Run the tests").

## Installation

With OPM:

```
opm get fadedreams/lua-resty-headprobe
```

Or clone the repo and copy `lib/resty/headprobe.lua` into a directory on your
`lua_package_path`:

```
git clone https://github.com/fadedreams/lua-resty-headprobe.git
```

## Quick example

```nginx
http {
    lua_shared_dict headprobe 1m;

    init_worker_by_lua_block {
        math.randomseed(ngx.time() + ngx.worker.pid())   -- different per worker
    }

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
| `max_fails` | `3` | failures that mark a server down. `0` switches health checks off |
| `fail_window` | `10` | seconds in which those failures must happen |
| `cooldown` | `5` | seconds a server stays down before it is tried again |

`weight` defaults to 1. A server with weight 3 receives about 3 times the
traffic of a server with weight 1:

```lua
servers = { {"10.0.0.1", 8080, 3}, {"10.0.0.2", 8080, 1} }
```

Bad options (for example weight 0 or a negative `max_fails`) are rejected by `new()`.

## Methods

| method | what it does |
|---|---|
| `lb:balance()` | call from `balancer_by_lua*`. Returns `true`, or `nil, err` when no server is left to try |
| `lb:release()` | call from `log_by_lua*`. Frees the request's in-flight slot |
| `lb:stats()` | returns a snapshot of the balancer (see below) |
| `lb:reset()` | clears all counters and marks (see below) |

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

## Health checks

headprobe watches the real requests, it sends no probe requests of its own.
Each failed attempt (the same failures that trigger a retry) counts against the
server. After `max_fails` failures within `fail_window` seconds the server is
marked down and gets no traffic for `cooldown` seconds, then it is used again.

* After the cooldown a server is on probation for `fail_window` seconds: one
  new failure sends it straight back down.
* If every server is marked down, headprobe uses them anyway instead of
  refusing all requests.
* The failure of a request's very last attempt is not counted, because nginx
  does not call the balancer again after it. With a single server, or when
  every server fails, some failures go uncounted.
* A server that answers with an error status (such as 500) is not a failure,
  unless you list that status in `proxy_next_upstream`, for example `http_503`.

## Stats and reset

`lb:stats()` returns a snapshot of the balancer:

```lua
{
  name = "default",
  servers = {
    { host = "10.0.0.1", port = 8080, weight = 3,
      inflight = 2,      -- requests running right now
      fails = 0,         -- recent failures that count towards max_fails
      down = false,      -- marked down?
      down_for = 0 },    -- seconds until it is tried again
    ...
  }
}
```

Show it as JSON from a location of your own (protect it, it is for operators):

```nginx
location = /headprobe-stats {
    allow 127.0.0.1;
    deny all;
    content_by_lua_block {
        ngx.header.content_type = "application/json"
        ngx.say(require("cjson").encode(lb:stats()))
    }
}
```

`lb:reset()` forgets all in-flight counts, failure counts, down marks and
probation for this balancer. Requests that are running when you call it finish
normally, and counters never go below 0.

## Run the tests

The tests need these tools on your `PATH`:

| tool | used for | Debian/Ubuntu package |
|---|---|---|
| `nginx` (OpenResty build) | runs the balancer and test backends | `openresty` |
| `ab` (ApacheBench) | generates load | `apache2-utils` |
| `curl` | reads results from the test server | `curl` |
| `python3` | helper for the test setup | `python3` |
| `bash`, `pkill` | run the script, stop old instances | `bash`, `procps` |

With OpenResty installed:

```
sudo apt install apache2-utils curl python3
ulimit -n 8192        # avoids the "worker_connections exceed open file limit" warning
cd test && ./run.sh
```

With the distribution's nginx instead of OpenResty, install the Lua modules too,
and add the matching `load_module` lines at the top of `test/nginx.conf`:

```
sudo apt install nginx libnginx-mod-http-lua lua-resty-core lua-resty-lrucache lua-cjson apache2-utils curl python3
```

All checks should pass: `Result: 20 passed, 0 failed`.

While nginx is running (remove the last `nginx -s stop` line of `run.sh`) you
can look at the live state with `curl localhost:8080/stats/main`.

## Author

fadedreams

## License

BSD 2-Clause. See `LICENSE`.
