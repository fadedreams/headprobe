# headprobe

A load balancer for OpenResty `balancer_by_lua*`, built step by step.

## Status

Step 1: random server selection. (Work in progress.)

## Run the tests

```
sudo apt install nginx libnginx-mod-http-lua lua-resty-core lua-resty-lrucache lua-cjson apache2-utils curl python3
cd test && ./run.sh
```
