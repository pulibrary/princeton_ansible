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

    # Sends PgCat's Prometheus metrics to SigNoz. PgCat cannot push OTLP, so
    # Alloy scrapes /metrics on this allocation and pushes OTLP to the
    # node's log-shipping Alloy on port 4318 (the same path traefik-wall
    # uses), which exports to SigNoz. A poststart sidecar: it starts after
    # PgCat, and the group's restart block (mode "delay") keeps a crashing
    # sidecar from failing a running allocation. During a deploy it must be
    # healthy too, so a broken sidecar config is rolled back by auto_revert.
    task "alloy" {
      driver = "docker"

      lifecycle {
        hook    = "poststart"
        sidecar = true
      }

      env {
        NODE_NAME = "${node.unique.name}"
      }

      config {
        # v1.22.0, multi-arch index digest, verified 2026-12-12.
        image = "docker.io/grafana/alloy:v1.22.0@sha256:9acc2529bc1edb7f5b2bd801dd8334ebc80c158e3a9e5526ecd7c9a273d43189"
        args = [
          "run",
          "--storage.path=/var/lib/alloy/data",
          "local/config.alloy",
        ]
      }

      template {
        destination = "local/config.alloy"
        data        = <<EOH
logging {
    level  = "warn"
    format = "logfmt"
}

prometheus.scrape "pgcat" {
    targets = [{
        __address__ = "{{ env "NOMAD_ADDR_metrics" }}",
    }]
    forward_to      = [otelcol.receiver.prometheus.bridge.receiver]
    scrape_interval = "60s"
    job_name        = "pgcat"
}

otelcol.receiver.prometheus "bridge" {
    output {
        metrics = [otelcol.processor.transform.resource_attrs.input]
    }
}

otelcol.processor.transform "resource_attrs" {
    error_mode = "propagate"

    metric_statements {
        context = "resource"
        statements = [
            "set(attributes[\"service.name\"], \"pgcat-staging\")",
            "set(attributes[\"deployment.environment\"], \"staging\")",
            "set(attributes[\"host.name\"], \"{{ env "NODE_NAME" }}\")",
        ]
    }

    output {
        metrics = [otelcol.processor.batch.default.input]
    }
}

otelcol.processor.batch "default" {
    timeout = "5s"
    output {
        metrics = [otelcol.exporter.otlphttp.node.input]
    }
}

otelcol.exporter.otlphttp "node" {
    client {
        endpoint = "http://{{ env "NOMAD_IP_metrics" }}:4318"
        tls {
            insecure = true
        }
    }
}
EOH
      }

      resources {
        cpu    = 100
        memory = 128
      }
    }
  }
}
