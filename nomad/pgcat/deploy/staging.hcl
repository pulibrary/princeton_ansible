# PgCat connection pooler for staging PostgreSQL.
# Deployed by playbooks/nomad_pgcat.yml (roles/pgcat -> roles/nomad_app).
# Clients reach it as lib-postgres-staging.princeton.edu:5432, which is the
# staging NGINX Plus pair (adc-dev) proxying TCP to this service via Consul.
# See nomad/pgcat/README.md.

# Passed by roles/nomad_app on every deploy; unused here.
variable "branch_or_sha" {
  type    = string
  default = "main"
}

# Keyed hash of the rendered pgcat.toml, set by roles/pgcat. Changing it makes
# a new job version, so config changes roll out one allocation at a time.
variable "config_checksum" {
  type    = string
  default = "unset"
}

variable "instance_count" {
  type    = number
  default = 2
}

job "pgcat-staging" {
  datacenters = ["dc1"]
  type        = "service"
  node_pool   = "staging"

  group "pgcat" {
    count = var.instance_count

    # One allocation per client, so losing a node leaves a pooler running.
    constraint {
      operator = "distinct_hosts"
      value    = "true"
    }

    # Deregister from Consul first, so the load balancer (resolver valid=5s)
    # stops sending new connections before PgCat starts draining.
    shutdown_delay = "10s"

    update {
      max_parallel      = 1
      health_check      = "checks"
      min_healthy_time  = "30s"
      healthy_deadline  = "5m"
      progress_deadline = "15m"
      auto_revert       = true
    }

    migrate {
      max_parallel     = 1
      health_check     = "checks"
      min_healthy_time = "30s"
    }

    restart {
      attempts = 10
      interval = "30m"
      delay    = "15s"
      mode     = "delay"
    }

    network {
      # Static host ports, the same inside the container. distinct_hosts
      # already limits a node to one allocation; Nomad only places one where
      # both ports are free. The load balancer still resolves addresses from
      # Consul SRV records.
      port "pg" {
        static = 6432
      }
      port "metrics" {
        static = 9930
      }

      dns {
        servers = ["172.17.0.1", "128.112.129.209", "8.8.8.8", "8.8.4.4"]
      }
    }

    # Health is PgCat's own listener. Upstream outages are deliberately not
    # part of the check: restarting the pooler cannot fix the database, and
    # PgCat retries the primary on each checkout (a primary is never banned).
    service {
      name = "pgcat-staging"
      port = "pg"
      tags = ["logging"]

      check {
        name     = "pgcat-tcp"
        type     = "tcp"
        port     = "pg"
        interval = "10s"
        timeout  = "2s"
      }

      check {
        name     = "pgcat-metrics"
        type     = "http"
        port     = "metrics"
        path     = "/metrics"
        interval = "15s"
        timeout  = "3s"
      }
    }

    task "pgcat" {
      driver = "docker"
      user   = "999:999"

      # SIGINT drains clients for shutdown_timeout (25s); SIGTERM would exit
      # at once. 30s is the Nomad client's default max_kill_timeout.
      kill_signal  = "SIGINT"
      kill_timeout = "30s"

      config {
        # v1.2.0, multi-arch index digest, verified 2026-12-05.
        image   = "ghcr.io/postgresml/pgcat:v1.2.0@sha256:627761f6dcbc8c0d17809445d7441518e2452c6d4fbdcc2a9986871d9e3e1176"
        ports   = ["pg", "metrics"]
        command = "pgcat"
        args    = ["${NOMAD_SECRETS_DIR}/pgcat.toml"]
      }

      env {
        RUST_LOG              = "info"
        PGCAT_CONFIG_CHECKSUM = var.config_checksum
      }

      # The whole config, passwords included, lives in the job's Nomad
      # Variable and is rendered into the secrets dir. change_mode noop: a new
      # config is applied by the rolling deployment that config_checksum
      # triggers, not by every allocation restarting at the same moment.
      template {
        destination = "${NOMAD_SECRETS_DIR}/pgcat.toml"
        change_mode = "noop"
        uid         = 1000999
        gid         = 1000999
        perms       = "0400"
        data        = <<EOF
{{- with nomadVar "nomad/jobs/pgcat-staging" -}}
{{ .PGCAT_TOML }}
{{- end -}}
EOF
      }

      resources {
        cpu    = 500
        memory = 256
      }
    }
  }
}
