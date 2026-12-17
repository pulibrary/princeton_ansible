variable "branch_or_sha" {
  type = string
  default = "main"
}
# Pinned Redis image tag. Set by playbooks/nomad_pdc_describe_redis.yml from
# `pdc_describe_nomad_redis_version` in
# group_vars/pdc_describe_nomad_redis/staging.yml.
variable "redis_version" {
  type = string
  default = "8.10.4-alpine"
}
job "pdc-describe-nomad-redis-staging" {
  datacenters = ["dc1"]
  type = "service"
  node_pool = "staging"
  # Set a higher priority because this job only works on the one box holding its data.
  priority = 60

  # pdc-describe's own Redis, separate from the shared redis-standalone-staging.
  # Not pinned to a named node: it runs wherever its host volume was created,
  # on a staging-pool client where 6379 is free. These already publish 6379:
  #   nomad-redis-client-staging1: redis-standalone-staging (shared Redis)
  #   nomad-client-staging1/3/4:   redis-staging (Sentinel, figgy-infrastructure)
  # Keep this list in sync with group_vars/pdc_describe_nomad_redis/staging.yml.
  group "redis" {
    count = 1

    constraint {
      attribute = "${node.unique.name}"
      operator = "!="
      value = "nomad-redis-client-staging1"
    }

    constraint {
      attribute = "${node.unique.name}"
      operator = "!="
      value = "nomad-client-staging1"
    }

    constraint {
      attribute = "${node.unique.name}"
      operator = "!="
      value = "nomad-client-staging3"
    }

    constraint {
      attribute = "${node.unique.name}"
      operator = "!="
      value = "nomad-client-staging4"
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

    restart {
      attempts = 10
      delay = "15s"
      render_templates = true
    }

    network {
      port "redis" {
        static = 6379
      }

      dns {
        servers = ["172.17.0.1"]
      }
    }

    service {
      name = "pdc-describe-nomad-redis-staging"
      port = "redis"
      tags = ["logging"]

      check {
        name = "redis-tcp"
        type = "tcp"
        port = "redis"
        interval = "10s"
        timeout = "2s"
      }

      check {
        name = "redis-ping"
        type = "script"
        task = "redis"
        command = "sh"
        args = ["-c", "redis-cli ping | grep -q PONG"]
        interval = "10s"
        timeout = "5s"
      }
    }

    volume "redis_data" {
      type = "host"
      source = "pdc-describe-nomad-redis-staging"
      access_mode = "single-node-single-writer"
      attachment_mode = "file-system"
    }

    task "redis" {
      driver = "docker"
      user = "999:999"

      config {
        image = "redis:${var.redis_version}"
        ports = ["redis"]
        entrypoint = ["redis-server"]
        args = ["/local/redis.conf"]
        extra_hosts = ["host.containers.internal:host-gateway"]
      }

      volume_mount {
        volume = "redis_data"
        destination = "/data"
      }

      template {
        destination = "local/redis.conf"
        change_mode = "restart"
        uid = 1000999
        gid = 1000999
        perms = "0640"
        data = <<EOF
        bind 0.0.0.0
        port 6379
        protected-mode no
        aclfile /local/redis-users.acl
        dir /data
        # Persist with both AOF and RDB snapshots; this instance holds state.
        appendonly yes
        appendfsync everysec
        save 3600 1 300 100 60 10000
        # Stay under the 1024 MB task limit so Redis refuses writes instead of
        # the container being OOM-killed. Sidekiq needs noeviction: evicting
        # keys would silently drop queued jobs.
        maxmemory 768mb
        maxmemory-policy noeviction
        EOF
      }

      # No password: pdc-describe builds redis://host:port/db with none, and
      # pdc-describe-redis-staging1 never had one. Add one once the app
      # supports PDC_REDIS_PASSWORD.
      template {
        destination = "local/redis-users.acl"
        change_mode = "restart"
        uid = 1000999
        gid = 1000999
        perms = "0640"
        data = <<EOF
        user default on nopass ~* &* +@all
        EOF
      }

      resources {
        cpu = 250
        memory = 1024
      }
    }
  }
}
