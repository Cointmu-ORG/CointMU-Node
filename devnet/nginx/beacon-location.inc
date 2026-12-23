# Shared by the HTTP (8080) and TLS (8443) beacon servers in beacon-proxy.conf.
location / {
    if ($beacon_raw_path_ok = 0) {
        return 400;
    }
    if ($beacon_allowed = 0) {
        return 405;
    }
    proxy_pass http://beacon:5052;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    # Needed for the SSE stream at /eth/v1/events.
    proxy_buffering off;
    proxy_read_timeout 1h;

    # The one write. A signed exit is about 300 bytes. The checks above do not carry over.
    location = /eth/v1/beacon/pool/voluntary_exits {
        client_max_body_size 1k;
        if ($beacon_raw_path_ok = 0) {
            return 400;
        }
        if ($beacon_allowed = 0) {
            return 405;
        }
        proxy_pass http://beacon:5052;
    }
}
