# SearXNG

Draft deployment for a private SearXNG instance. The web UI is available only through the Tailscale Ingress as `searxng`; the cluster Service is also available to the future MCP deployment in `myai`.

The pod contains SearXNG and a pinned `hapheus/torproxy` sidecar. SearXNG sends engine requests through `socks5h://127.0.0.1:9050` and sets `using_tor_proxy: true`, so it checks the exit with Tor Project instead of silently using a clearnet connection. The sidecar's SOCKS listener accepts loopback clients only, and its readiness probe waits for a verified Tor egress.

The engine allowlist contains Yahoo, Wikipedia, and Wikidata. Yahoo is explicitly enabled, Wikipedia and Wikidata include list output, and Wikidata has a Tor-appropriate timeout. SearXNG's entrypoint waits for verified Tor health before starting, with a startup probe covering the bootstrap period.

Autocomplete and favicon resolution are disabled, and result images use SearXNG's proxy. Tor does not make the browser-to-SearXNG connection anonymous: keep the Ingress private, and remember that following a result link directly can still reveal the browser's IP address.

After applying the draft, verify the sidecar from its own container:

```sh
kubectl -n searxng exec deployment/searxng -c tor -- \
  curl --fail --silent http://127.0.0.1:8081/health
kubectl -n searxng exec deployment/searxng -c tor -- \
  curl --fail --silent --socks5-hostname 127.0.0.1:9050 \
  https://check.torproject.org/api/ip
```

The second command should return `"IsTor": true`. The Tor image is a third-party image pinned by digest; replace it with an independently built Tor image if you want to avoid that supply-chain dependency.
