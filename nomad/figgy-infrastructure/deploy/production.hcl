locals {
  rabbitmq_hosts = ["nomad-client-prod3", "nomad-client-prod4", "nomad-client-prod5"]
}
variable "branch_or_sha" {
  type = string
  default = "main"
}
job "figgy-infrastructure-production" {
  datacenters = ["dc1"]
  type = "service"
  node_pool = "production"
  # Set a higher priority because this job only works on these boxes.
  priority = 60

  group "memcached" {
    count = 1
    # Remove from consul, wait 10s, then shut down.
    shutdown_delay = "10s"

    update {
      max_parallel = 1
      health_check = "checks"
      min_healthy_time = "30s"
      healthy_deadline = "5m"
      progress_deadline = "15m"
      auto_revert = true
    }

    migrate {
      max_parallel = 1
      health_check = "checks"
      min_healthy_time = "30s"
    }

    network {
      port "memcached" {
        to = 11211
      }

      dns {
        servers = ["172.17.0.1", "128.112.129.209", "8.8.8.8", "8.8.4.4"]
      }
    }

    service {
      port = "memcached"
      tags = ["logging"]

      check {
        type = "tcp"
        port = "memcached"
        interval = "10s"
        timeout = "2s"
      }
    }

    task "memcached" {
      driver = "docker"

      config {
        image = "memcached:1.6-alpine"
        ports = ["memcached"]
        extra_hosts = ["host.containers.internal:host-gateway"]
        args = [
          # 512 MB of cache. It was 64 before, but y'know, we got ram.
          "--memory-limit=512",
          "--threads=4",
          # 4MB largest single thing cached.
          "--max-item-size=4M"
        ]
      }
      resources {
        cpu = 1000
        memory = 1024
      }
    }
  }

  group "rabbitmq" {
    count = length(local.rabbitmq_hosts)

    constraint {
      attribute = "${node.unique.name}"
      operator = "set_contains_any"
      value = join(",", local.rabbitmq_hosts)
    }

    # Remove from consul, wait 10s, then shut down.
    shutdown_delay = "10s"

    update {
      max_parallel = 1
      health_check = "checks"
      min_healthy_time = "30s"
      healthy_deadline = "5m"
      progress_deadline = "15m"
      auto_revert = true
    }

    migrate {
      max_parallel = 1
      health_check = "checks"
      min_healthy_time = "30s"
    }

    network {
      port "amqp" {
        static = 5672
      }
      port "management" {
        static = 15672
      }
      # Yay erlang. Change this so we can run other erlang stuff if we want.
      port "epmd" {
        static = 24369
      }
      # Port for rabbit chatter.
      port "dist" {
        static = 25672
      }

      dns {
        servers = ["172.17.0.1", "128.112.129.209", "8.8.8.8", "8.8.4.4"]
      }
    }

    service {
      name = "rabbitmq-production"
      port = "amqp"
      tags = ["logging"]

      check {
        name = "amqp-listener"
        type = "tcp"
        port = "amqp"
        interval = "10s"
        timeout = "2s"
      }

      check {
        name = "rabbitmq-running"
        type = "script"
        task = "rabbitmq"
        command = "rabbitmq-diagnostics"
        args = ["-q", "check_running"]
        interval = "30s"
        timeout = "20s"
      }
    }

    service {
      name = "rabbitmq-production-management"
      port = "management"

      check {
        name = "management-ui"
        type = "http"
        port = "management"
        path = "/"
        interval = "30s"
        timeout = "5s"
      }
    }

    volume "rabbitmq_data" {
      type = "host"
      source = "rabbitmq"
    }

    task "rabbitmq" {
      driver = "docker"
      user = "999:999"

      config {
        image = "rabbitmq:4.3-management"
        hostname = "${node.unique.name}.lib.princeton.edu"
        ports = ["amqp", "management", "epmd", "dist"]

        volumes = [
          "local/rabbitmq.conf:/etc/rabbitmq/conf.d/20-cluster.conf",
          "local/enabled_plugins:/etc/rabbitmq/enabled_plugins",
        ]

        extra_hosts = ["host.containers.internal:host-gateway"]
      }

      volume_mount {
        volume = "rabbitmq_data"
        destination = "/var/lib/rabbitmq"
      }

      env {
        RABBITMQ_USE_LONGNAME = "true"
        RABBITMQ_NODENAME = "rabbit@${node.unique.name}.lib.princeton.edu"
        RABBITMQ_DIST_PORT = "${NOMAD_PORT_dist}"
        ERL_EPMD_PORT = "${NOMAD_PORT_epmd}"
      }

      template {
        destination = "${NOMAD_SECRETS_DIR}/env.vars"
        env = true
        change_mode = "restart"
        data = <<EOF
        {{- with nomadVar "nomad/jobs/figgy-infrastructure-production" -}}
        RABBITMQ_DEFAULT_USER={{ .RABBITMQ_USER }}
        RABBITMQ_DEFAULT_PASS={{ .RABBITMQ_PASSWORD }}
        RABBITMQ_ERLANG_COOKIE={{ .RABBITMQ_ERLANG_COOKIE }}
        {{- end -}}
        EOF
      }

      template {
        destination = "local/rabbitmq.conf"
        change_mode = "restart"
        data = <<EOF
        cluster_name = figgy-production

        cluster_formation.peer_discovery_backend = classic_config
        cluster_formation.discovery_retry_limit = unlimited
        %{ for i, h in local.rabbitmq_hosts ~}
        cluster_formation.classic_config.nodes.${i + 1} = rabbit@${h}.lib.princeton.edu
        %{ endfor ~}

        quorum_queue.continuous_membership_reconciliation.enabled = true
        quorum_queue.continuous_membership_reconciliation.target_group_size = 3
        quorum_queue.continuous_membership_reconciliation.interval = 60000

        # Make the default queue a quorum, so it can survive one node dying.
        default_queue_type = quorum

        management.tcp.port = {{ env "NOMAD_PORT_management" }}
        EOF
      }

      template {
        destination = "local/enabled_plugins"
        change_mode = "restart"
        data = "[rabbitmq_management,rabbitmq_prometheus,rabbitmq_shovel,rabbitmq_shovel_management].\n"
      }

      resources {
        cpu = 1000
        memory = 2048
      }
    }
  }
}
