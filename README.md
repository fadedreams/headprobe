# headprobe

A load balancer for OpenResty `balancer_by_lua*`, based on the
"power of two choices" algorithm.

For each request it picks two different random servers, probes how many
requests each is handling right now, and sends the request to the less busy one.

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
            if not ok then ngx.log(ngx.ERR, err); return ngx.exit(500) end
        }
    }

    server {
        listen 80;
        location / {
            proxy_pass http://backend;
            log_by_lua_block { lb:release() }   -- required: frees the in-flight slot
        }
    }
}
```

## Status

Work in progress. Implemented so far: two-choice selection using in-flight counters.

## Run the tests

```
sudo apt install nginx libnginx-mod-http-lua lua-resty-core lua-resty-lrucache lua-cjson apache2-utils curl python3
cd test && ./run.sh
```
