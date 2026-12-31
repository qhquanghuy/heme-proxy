{ defaultPackage }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    mkIf
    mkOption
    types
    ;

  cfg = config.services.heme-proxy;
  active = lib.filterAttrs (_: instance: instance.enable) cfg;
  defaultUser = "heme-proxy";
  defaultGroup = "heme-proxy";
  toml = pkgs.formats.toml { };

  hasDefaultUser = lib.any (i: i.user == defaultUser) (lib.attrValues active);
  createDefaultGroup = hasDefaultUser || lib.any (i: i.group == defaultGroup) (lib.attrValues active);

  instanceModule =
    { name, ... }:
    {
      options = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Whether to run this heme-proxy instance.";
        };
        package = mkOption {
          type = types.package;
          default = defaultPackage;
          description = "The heme-proxy package to run.";
        };
        settings = mkOption {
          type = toml.type;
          default = { };
          description = ''
            TOML configuration written to a generated file. Mutually exclusive
            with `configFile`. The CA paths are filled from `ca`.
          '';
        };
        configFile = mkOption {
          type = types.nullOr types.path;
          default = null;
          description = ''
            Path to a TOML configuration file. Mutually exclusive with
            `settings`. The file must use the runtime credential paths
            `/run/credentials/heme-proxy-${name}.service/ca.crt` and `ca.key`
            for the CA, unless it embeds other runtime paths itself.
          '';
        };
        ca = {
          certFile = mkOption {
            type = types.path;
            description = "Path to the CA certificate.";
          };
          keyFile = mkOption {
            type = types.path;
            example = "/run/secrets/heme-proxy-ca.key";
            description = "Runtime path to the CA private key. Do not use a Nix store path.";
          };
        };
        credentials = mkOption {
          type = types.attrsOf types.str;
          default = { };
          description = "Extra systemd credentials mapped as name -> runtime path.";
        };
        user = mkOption {
          type = types.str;
          default = defaultUser;
          description = "User to run the service as.";
        };
        group = mkOption {
          type = types.str;
          default = defaultGroup;
          description = "Group to run the service as.";
        };
        extraGroups = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Supplementary groups for reading runtime files.";
        };
      };
    };

  mkConfig =
    name: instance:
    if instance.configFile != null then
      instance.configFile
    else
      toml.generate "heme-proxy-${name}.toml" (
        lib.recursiveUpdate instance.settings {
          tls = {
            ca_cert = "/run/credentials/heme-proxy-${name}.service/ca.crt";
            ca_key = "/run/credentials/heme-proxy-${name}.service/ca.key";
          };
        }
      );
in
{
  options.services.heme-proxy = mkOption {
    type = types.attrsOf (types.submodule instanceModule);
    default = { };
    description = "Named heme-proxy instances. Each key becomes heme-proxy-<name>.service.";
  };

  config = mkIf (active != { }) {
    assertions = lib.concatLists (
      lib.mapAttrsToList (name: instance: [
        {
          assertion = (instance.configFile == null) != (instance.settings == { });
          message = "services.heme-proxy.${name}: set exactly one of configFile or settings.";
        }
        {
          assertion = !(instance.credentials ? "ca.crt") && !(instance.credentials ? "ca.key");
          message = "services.heme-proxy.${name}: credentials names ca.crt and ca.key are reserved.";
        }
      ]) active
    );

    users.users = mkIf hasDefaultUser {
      heme-proxy = {
        isSystemUser = true;
        group = defaultGroup;
        description = "heme-proxy egress proxy";
      };
    };

    users.groups = mkIf createDefaultGroup {
      heme-proxy = { };
    };

    systemd.services = lib.mapAttrs' (
      name: instance:
      let
        unit = "heme-proxy-${name}";
        credentials = [
          "ca.crt:${instance.ca.certFile}"
          "ca.key:${instance.ca.keyFile}"
        ]
        ++ lib.mapAttrsToList (credential: path: "${credential}:${path}") instance.credentials;
      in
      lib.nameValuePair unit {
        description = "heme-proxy service (${name})";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        serviceConfig = {
          ExecStart = "${lib.getExe instance.package} --config ${mkConfig name instance}";
          User = instance.user;
          Group = instance.group;
          LoadCredential = credentials;
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          UMask = "0077";
        }
        // lib.optionalAttrs (instance.extraGroups != [ ]) {
          SupplementaryGroups = instance.extraGroups;
        };
      }
    ) active;
  };
}
