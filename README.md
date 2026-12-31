# heme-proxy

Transparent egress proxy with TLS MITM, gate rules, and auth attachments.

## Build without Nix

Install Blood, then run from the repository:

```sh
blood check
blood test
blood build --release heme_proxy.main -o heme-proxy
```

`std` comes from the compiler's sealed `std-store`. `package.lock` pins the Blood packages fetched by `.Blood`.

## Nix

```sh
nix build
nix develop
```

The flake uses blood-nix and builds the package from `package.blood` and `package.lock`. It does not use a generated workspace.

## NixOS service

Import `nixosModules.default` and define one or more instances under `services.heme-proxy.<name>`:

```nix
{
  inputs.heme-proxy.url = "github:qhquanghuy/heme-proxy";

  imports = [ inputs.heme-proxy.nixosModules.default ];

  services.heme-proxy.main = {
    settings = {
      proxy = {
        http_listen = "127.0.0.1:8080";
        https_listen = "127.0.0.1:8443";
        upstream_deny_cidrs = [ "127.0.0.0/8" ];
      };
      tls.leaf_expiry_hours = 72;
      metrics.listen = "127.0.0.1:9090";
      log.level = "info";
      gate = {
        warn = false;
        default = "deny";
        rule = [
          { host = "example.com"; action = "allow"; }
        ];
      };
    };
    ca = {
      certFile = "/run/secrets/heme-proxy-ca.crt";
      keyFile = "/run/secrets/heme-proxy-ca.key";
    };
  };
}
```

Each key is an instance, so `main` becomes `heme-proxy-main.service`. The service runs as the unprivileged `heme-proxy` system user and group by default. Override `user`, `group`, or `extraGroups` per instance if needed.

The CA cert and key are copied to systemd credentials at `/run/credentials/heme-proxy-<name>.service/ca.crt` and `ca.key`. `settings` fills `tls.ca_cert` and `tls.ca_key` automatically, so `ca.keyFile` must be a runtime path from a secret manager, not a Nix store path. With `configFile`, point those two config values at the same credential paths; extra files can be loaded through `credentials`.

The module does not open firewall ports or bind privileged ports. Use high ports and your own firewall/NAT rules. If a port below 1024 is required, grant `CAP_NET_BIND_SERVICE` deliberately.

Additional instances use their own key and unit:

```nix
services.heme-proxy.other = {
  configFile = "/etc/heme-proxy/other.toml";
  ca = {
    certFile = "/run/secrets/heme-proxy-ca.crt";
    keyFile = "/run/secrets/heme-proxy-ca.key";
  };
};
```
