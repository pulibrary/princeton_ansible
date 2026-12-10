variable "branch_or_sha" {
  type = string
  default = "main"
}

job "traefik-wall-staging" {
  region      = "global"
  datacenters = ["dc1"]
  type        = "service"
  node_pool = "staging"

  group "sessions" {
    count = 1

    network {
      port "redis" {
        static = 6381
        to     = 6379
      }
    }

    service {
      name = "traefik-wall-staging-sessions"
      port = "redis"

      check {
        type     = "tcp"
        port     = "redis"
        interval = "10s"
        timeout  = "2s"
      }
    }

    task "redis" {
      driver = "docker"

      config {
        image = "redis:8.10-alpine"
        ports = ["redis"]
        args  = ["/secrets/redis.conf"]
        readonly_rootfs = true
        cap_drop = ["ALL"]
        security_opt = [
          "no-new-privileges"
        ]
      }

      template {
        destination = "${NOMAD_SECRETS_DIR}/redis.conf"
        change_mode = "restart"
        data = <<EOF
save ""
appendonly no
maxmemory 64mb
maxmemory-policy volatile-lru
{{- with nomadVar "nomad/jobs/traefik-wall-staging" }}
requirepass {{ .OAUTH2_REDIS_PASSWORD }}
{{- end }}
EOF
      }

      resources {
        cpu    = 100
        memory = 96
      }
    }
  }

  group "traefik-high-challenge" {
    # Only one high challenge node, otherwise everyone gets captcha'd twice.
    count = 1

    update {
      canary = 1
      auto_promote = true
      auto_revert = true
    }

    network {
      port "http" { }
      port "traefik" { }
      port "metrics" { }
      port "oauth2" { to = 4180 }

      dns {
        servers = ["172.17.0.1", "128.112.129.209"]
      }
    }

    service {
      name = "traefik-wall-staging"
      tags = ["highchallenge", "node-${NOMAD_ALLOC_INDEX}"]
      canary_tags = ["canary"]
      port = "http"

      check {
        type     = "http"
        port     = "traefik"
        interval = "10s"
        timeout  = "2s"
        path = "/ping"
      }
    }
    service {
      name = "traefik-wall-staging-metrics"
      tags = ["highchallenge", "staging", "metrics"]
      port = "metrics"
    }

    task "traefik" {
      driver = "docker"

      env {
        # Challenge after only 1 request.
        rate_limit = 1
        # Don't track IPs really, everyone's getting challenged.
        # This groups by xx.<>.<>.<>.<>
        subnet_mask = 8
      }

      config {
        image        = "docker.io/library/traefik:v3.7"
        ports = ["http", "traefik", "metrics"]

        volumes = [
          "local/traefik.yml:/etc/traefik/traefik.yml",
          "local/traefik-config:/etc/traefik/config.d",
          "local/challenge.tmpl.html:/challenge.tmpl.html"
        ]
        extra_hosts = ["host.containers.internal:host-gateway"]
      }

      # Static Configuration
      artifact {
        source = "https://raw.githubusercontent.com/pulibrary/princeton_ansible/${ var.branch_or_sha }/nomad/traefik-wall/deploy/traefik.tpl.yml"
      }

      template {
        source = "local/traefik.tpl.yml"
        destination = "local/traefik.yml"
      }

      consul {}

      # Plugin Configuration
      artifact {
        source = "https://raw.githubusercontent.com/pulibrary/princeton_ansible/${ var.branch_or_sha }/nomad/traefik-wall/deploy/bot-plugin-staging.tpl.yml"
      }

      template {
        source = "local/bot-plugin-staging.tpl.yml"
        destination = "local/traefik-config/bot-plugin.yml"
      }

      # Plugin Challenge Template
      artifact {
        source = "https://raw.githubusercontent.com/pulibrary/princeton_ansible/${ var.branch_or_sha }/nomad/traefik-wall/deploy/challenge.tmpl.html"
        destination = "local/challenge.tmpl.html"
        mode = "file"
      }

      # Site Configuration.
      artifact {
        source = "https://raw.githubusercontent.com/pulibrary/princeton_ansible/${ var.branch_or_sha }/nomad/traefik-wall/deploy/sites/sites-staging.yml"
        destination = "local/traefik-config"
      }

      resources {
        cpu    = 1000
        memory = 512
      }
    }

    task "oauth2-proxy" {
      driver = "docker"

      identity {
        name = "entra"
        aud  = ["api://AzureADTokenExchange"]
        file = true
        ttl  = "15m"
      }

      config {
        image = "quay.io/oauth2-proxy/oauth2-proxy:v7.15.6"
        ports = ["oauth2"]
        readonly_rootfs = true
        cap_drop = ["ALL"]
        security_opt = [
          "no-new-privileges"
        ]
      }

      env {
        OAUTH2_PROXY_HTTP_ADDRESS = "0.0.0.0:4180"
        OAUTH2_PROXY_PROVIDER = "entra-id"
        OAUTH2_PROXY_CLIENT_ID = "15e948ac-f279-4bac-a0f3-76b40e07a7ca"
        OAUTH2_PROXY_OIDC_ISSUER_URL = "https://login.microsoftonline.com/2ff60116-7431-425d-b5af-077d7791bda4/v2.0"
        OAUTH2_PROXY_SCOPE = "openid email profile offline_access"
        OAUTH2_PROXY_COOKIE_REFRESH = "1h"
        OAUTH2_PROXY_ENTRA_ID_FEDERATED_TOKEN_AUTH = "true"
        AZURE_FEDERATED_TOKEN_FILE = "/secrets/nomad_entra.jwt"
        OAUTH2_PROXY_REDIRECT_URL = "https://traefik-staging.lib.princeton.edu/oauth2/callback"
        OAUTH2_PROXY_EMAIL_DOMAINS = "*"
        OAUTH2_PROXY_OIDC_GROUPS_CLAIM = "roles"
        OAUTH2_PROXY_ALLOWED_GROUPS = "TraefikAdmin"
        OAUTH2_PROXY_UPSTREAMS = "static://202"
        OAUTH2_PROXY_REVERSE_PROXY = "true"
        OAUTH2_PROXY_TRUSTED_PROXY_IPS = "172.16.0.0/12"
        OAUTH2_PROXY_SKIP_PROVIDER_BUTTON = "true"
        OAUTH2_PROXY_SESSION_STORE_TYPE = "redis"
        OAUTH2_PROXY_REDIS_CONNECTION_URL = "redis://traefik-wall-staging-sessions.service.consul:6381"
      }

      template {
        destination = "${NOMAD_SECRETS_DIR}/env.vars"
        env = true
        change_mode = "restart"
        data = <<EOF
        {{- with nomadVar "nomad/jobs/traefik-wall-staging" -}}
        OAUTH2_PROXY_COOKIE_SECRET = '{{ .OAUTH2_COOKIE_SECRET }}'
        OAUTH2_PROXY_REDIS_PASSWORD = '{{ .OAUTH2_REDIS_PASSWORD }}'
        {{- end -}}
        EOF
      }

      resources {
        cpu    = 200
        memory = 128
      }
    }
  }
}
