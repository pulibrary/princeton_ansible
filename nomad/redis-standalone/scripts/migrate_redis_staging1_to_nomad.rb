#!/usr/bin/env ruby
# frozen_string_literal: true

# Move lib-redis-staging1 to the Nomad-hosted Redis (redis-standalone-staging)
# with as little write downtime as possible. Ruby standard library only; run it
# with the devbox Ruby:
#
#   devbox run -- ruby nomad/redis-standalone/scripts/migrate_redis_staging1_to_nomad.rb --help
#
# Every subcommand is a dry run unless --execute is given. A dry run still
# connects and runs read-only commands (INFO, DBSIZE, SCAN, RANDOMKEY, TYPE,
# GET...). Commands that change a server (REPLICAOF, CLIENT PAUSE, CONFIG SET,
# RESTORE, DEL) are only logged.
#
# Runbook: docs/runbook-redis-staging1-to-nomad.md

require 'digest'
require 'openssl'
require 'optparse'
require 'resolv'
require 'socket'
require 'time'

module RedisMigrate
  class Error < StandardError; end

  # A Redis error reply ("-ERR ..."). Pipelines return these instead of raising.
  class CommandError < Error; end

  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def self.text(value)
    value.nil? ? nil : String.new(value.to_s, encoding: Encoding::UTF_8)
  end

  # Timestamped log lines to stdout and, with --log, appended to a file.
  class Log
    def initialize(path)
      $stdout.sync = true
      @file = path && File.open(path, 'a')
      @file&.sync = true
    end

    %w[INFO WARN ERROR OK DRY].each do |level|
      define_method(level.downcase) { |msg| write(level, msg) }
    end

    private

    def write(level, msg)
      line = "#{Time.now.utc.iso8601(3)} #{level.ljust(5)} #{msg}"
      $stdout.puts(line)
      @file&.puts(line)
    end
  end

  # Where a server is, plus the address the *other* server should use to reach
  # it for replication (they can differ, e.g. a container's view of DNS).
  Endpoint = Struct.new(:name, :host, :port, :username, :password, :tls,
                        :replica_host, :replica_port, keyword_init: true) do
    def to_s
      "#{host}:#{port}#{tls ? ' (tls)' : ''}#{password ? ' (auth)' : ''}"
    end
  end

  # A minimal RESP2 client: enough for admin commands and pipelined copies.
  class Conn
    attr_reader :endpoint

    def initialize(endpoint, timeout:)
      @endpoint = endpoint
      @timeout = timeout
      @db = 0
    end

    def name
      @endpoint.name
    end

    def connect
      sock = Socket.tcp(@endpoint.host, @endpoint.port, connect_timeout: @timeout)
      sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      @io = @endpoint.tls ? wrap_tls(sock) : sock
      @buf = String.new(capacity: 65_536, encoding: Encoding::BINARY)
      @pos = 0
      authenticate if @endpoint.password
      self
    rescue SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError => e
      raise Error, "#{name}: cannot connect to #{@endpoint.host}:#{@endpoint.port}: #{e.message}"
    end

    def call(*args)
      write_commands([args])
      reply = read_reply
      raise CommandError, "#{name}: #{redact(args).join(' ')}: #{reply.message}" if reply.is_a?(CommandError)

      reply
    end

    # Sends every command before reading any reply. Error replies come back as
    # CommandError objects. Must not contain SELECT (the db is tracked here).
    def pipeline(commands)
      return [] if commands.empty?

      write_commands(commands)
      commands.map { read_reply }
    end

    def select(db)
      return if @db == db

      call('SELECT', db)
      @db = db
    end

    def info(section = nil)
      raw = RedisMigrate.text(section ? call('INFO', section) : call('INFO'))
      raw.each_line.with_object({}) do |line, h|
        line = line.strip
        next if line.empty? || line.start_with?('#')

        key, value = line.split(':', 2)
        h[key] = value
      end
    end

    # {db_number => {"keys" => n, "expires" => n, ...}}
    def keyspace
      info('keyspace').each_with_object({}) do |(key, value), h|
        m = key.match(/\Adb(\d+)\z/) or next
        h[m[1].to_i] = value.split(',').to_h { |kv| k, v = kv.split('=', 2); [k, v.to_i] }
      end
    end

    def dbsize(db)
      select(db)
      call('DBSIZE')
    end

    def config_get(param)
      reply = call('CONFIG', 'GET', param)
      RedisMigrate.text(reply[1])
    rescue CommandError
      nil # CONFIG renamed or disabled
    end

    def redact(args)
      up = args.map { |a| a.to_s.upcase }
      args.each_with_index.map do |arg, i|
        secret = (up[0] == 'AUTH' && i == args.size - 1 && i.positive?) ||
                 (up[0] == 'CONFIG' && %w[MASTERAUTH REQUIREPASS].include?(up[2]) && i == 3)
        secret ? '********' : RedisMigrate.text(arg)
      end
    end

    private

    def wrap_tls(sock)
      ctx = OpenSSL::SSL::SSLContext.new
      ctx.set_params(verify_mode: OpenSSL::SSL::VERIFY_PEER)
      ssl = OpenSSL::SSL::SSLSocket.new(sock, ctx)
      ssl.hostname = @endpoint.host
      ssl.sync_close = true
      ssl.connect
      ssl.post_connection_check(@endpoint.host)
      ssl
    end

    def authenticate
      args = @endpoint.username ? ['AUTH', @endpoint.username, @endpoint.password] : ['AUTH', @endpoint.password]
      call(*args)
    end

    def write_commands(commands)
      out = String.new(encoding: Encoding::BINARY)
      commands.each do |args|
        out << "*#{args.size}\r\n"
        args.each do |arg|
          s = arg.to_s.b
          out << "$#{s.bytesize}\r\n" << s << "\r\n"
        end
      end
      @io.write(out)
    end

    def read_reply
      line = read_line
      body = line.byteslice(1, line.bytesize - 1)
      case line[0]
      when '+' then body
      when '-' then CommandError.new(RedisMigrate.text(body))
      when ':' then body.to_i
      when '$'
        len = body.to_i
        len.negative? ? nil : read_bytes(len)
      when '*'
        len = body.to_i
        len.negative? ? nil : Array.new(len) { read_reply }
      else
        raise Error, "#{name}: unexpected reply #{line.inspect}"
      end
    end

    def read_line
      loop do
        i = @buf.index("\r\n", @pos)
        if i
          line = @buf.byteslice(@pos, i - @pos)
          @pos = i + 2
          return line
        end
        fill
      end
    end

    def read_bytes(len)
      fill while @buf.bytesize - @pos < len + 2
      data = @buf.byteslice(@pos, len)
      @pos += len + 2
      data
    end

    def fill
      if @pos.positive?
        @buf = @buf.byteslice(@pos, @buf.bytesize - @pos)
        @pos = 0
      end
      loop do
        chunk = @io.read_nonblock(65_536, exception: false)
        case chunk
        when :wait_readable
          IO.select([@io], nil, nil, @timeout) or raise Error, "#{name}: no reply within #{@timeout}s"
        when :wait_writable
          IO.select(nil, [@io], nil, @timeout) or raise Error, "#{name}: no reply within #{@timeout}s"
        when nil
          raise Error, "#{name}: connection closed by server"
        else
          @buf << chunk
          return
        end
      end
    end
  end

  class Migrator
    SIZE_COMMAND = {
      'string' => 'STRLEN', 'list' => 'LLEN', 'set' => 'SCARD',
      'zset' => 'ZCARD', 'hash' => 'HLEN', 'stream' => 'XLEN'
    }.freeze

    def initialize(opts, log)
      @o = opts
      @log = log
      @src = Conn.new(opts[:source], timeout: opts[:timeout])
      @tgt = Conn.new(opts[:target], timeout: opts[:timeout])
    end

    def run(command)
      @log.info("#{command} (#{@o[:execute] ? 'EXECUTE' : 'DRY RUN'}) mode=#{@o[:mode]} " \
                "source=#{@o[:source]} target=#{@o[:target]}")
      @src.connect
      @tgt.connect
      send("cmd_#{command}")
    end

    # --- preflight ----------------------------------------------------------

    def cmd_preflight
      problems = []
      versions = {}
      [@src, @tgt].each do |c|
        srv = c.info('server')
        mem = c.info('memory')
        rep = c.info('replication')
        versions[c.name] = Gem::Version.new(srv['redis_version'])
        @log.info("#{c.name}: redis #{srv['redis_version']} role=#{rep['role']} " \
                  "used_memory=#{mem['used_memory_human']} maxmemory=#{mem['maxmemory_human']} " \
                  "policy=#{mem['maxmemory_policy']}")
        @log.info("#{c.name}: appendonly=#{c.config_get('appendonly').inspect} save=#{c.config_get('save').inspect} " \
                  "databases=#{c.config_get('databases').inspect} repl-backlog-size=#{c.config_get('repl-backlog-size').inspect}")
        ks = c.keyspace
        @log.info("#{c.name}: keyspace empty") if ks.empty?
        ks.sort.each { |db, s| @log.info("#{c.name}: db#{db} keys=#{s['keys']} expires=#{s['expires']}") }
      end

      if versions[@tgt.name] < versions[@src.name]
        problems << "target runs Redis #{versions[@tgt.name]}, older than the source's #{versions[@src.name]}; " \
                    'replication and RESTORE need target >= source'
      end

      used = @src.info('memory')['used_memory'].to_i
      max = @tgt.info('memory')['maxmemory'].to_i
      if max.zero?
        @log.warn('target has no maxmemory; only the Nomad task memory limit caps it')
      elsif used > max * 0.75
        problems << "source uses #{used} bytes, more than 75% of the target's maxmemory (#{max})"
      else
        @log.ok("memory headroom: source uses #{used} bytes, target maxmemory #{max}")
      end

      databases = @tgt.config_get('databases').to_i
      highest = @src.keyspace.keys.max
      if highest && databases.positive? && highest >= databases
        problems << "source uses db#{highest} but the target only has #{databases} databases"
      end

      modules = begin
        @src.call('MODULE', 'LIST')
      rescue CommandError
        []
      end
      problems << "source has modules loaded (#{modules.size}); they are not migrated" if modules.any?

      users = begin
        @src.call('ACL', 'USERS').map { |u| RedisMigrate.text(u) }
      rescue CommandError
        []
      end
      @log.warn("source has ACL users #{users.join(', ')}; users are not copied") if users.size > 1

      kind, s_rep, t_rep = topology
      case kind
      when :forward then @log.info('target already replicates the source (sync has run)')
      when :reverse then @log.warn('already cut over: the source replicates the target')
      when :split
        keys = total_keys(@tgt)
        if keys.positive?
          @log.warn("target is a master holding #{keys} keys; `sync` in replicate mode refuses unless --force (which deletes them)")
        end
      else
        problems << "unexpected topology: source role=#{s_rep['role']}, target role=#{t_rep['role']} " \
                    "master=#{t_rep['master_host']}:#{t_rep['master_port']}"
      end
      problems << 'source is not a master' unless s_rep['role'] == 'master' || kind == :reverse

      client_summary(@src)
      client_summary(@tgt)

      if problems.empty?
        @log.ok('preflight passed')
        0
      else
        problems.each { |p| @log.error(p) }
        @log.error("preflight FAILED (#{problems.size} problem(s))")
        1
      end
    end

    # --- sync ---------------------------------------------------------------

    def cmd_sync
      @o[:mode] == 'copy' ? sync_copy : sync_replicate
    end

    def sync_replicate
      kind, _s, t = topology
      case kind
      when :forward
        @log.info('target already replicates the source; nothing to start')
      when :reverse
        raise Error, 'already cut over (the source replicates the target); run verify or rollback, not sync'
      when :other
        raise Error, "target replicates #{t['master_host']}:#{t['master_port']}, not the source; fix that by hand first"
      when :split
        keys = total_keys(@tgt)
        if keys.positive? && !@o[:force]
          raise Error, "target is a master holding #{keys} keys and REPLICAOF would delete them. If cutover already " \
                       'happened without reverse replication, those are live app writes: do not run sync. ' \
                       'Use --force only if the target data is disposable.'
        end
        @log.warn("--force: the target's #{keys} keys will be replaced by the source's data") if keys.positive?
        set_masterauth(@tgt, @o[:source])
        mutate(@tgt, 'REPLICAOF', @o[:source].replica_host, @o[:source].replica_port)
      end
      return dry_done unless @o[:execute]

      st = wait_for_link(@src, @tgt, timeout: @o[:sync_timeout])
      @log.ok("target in sync with the source (lag #{st[:lag]} bytes)")
      @log.warn('a Nomad restart of the target drops REPLICAOF (it is not in redis.conf); re-run sync if that happens')
      cmd_verify
    end

    def sync_copy
      kind, = topology
      raise Error, "copy mode needs both servers to be masters (topology: #{kind})" unless kind == :split

      ks = @src.keyspace
      unless @o[:execute]
        ks.sort.each { |db, s| @log.dry("would copy db#{db}: #{s['keys']} keys with DUMP/RESTORE REPLACE") }
        return dry_done
      end
      ks.keys.sort.each { |db| copy_db(@src, @tgt, db) }
      cmd_verify
    end

    # --- verify -------------------------------------------------------------

    def cmd_verify
      kind, = topology
      primary, replica = kind == :reverse ? [@tgt, @src] : [@src, @tgt]
      ok = true
      case kind
      when :forward, :reverse
        begin
          st = wait_for_link(primary, replica, timeout: @o[:verify_timeout])
          @log.ok("replication #{primary.name} -> #{replica.name}: link up, offsets " \
                  "#{st[:primary_offset]}/#{st[:replica_offset]} (lag #{st[:lag]})")
        rescue Error => e
          @log.error(e.message)
          ok = false
        end
      when :split
        @log.warn('both servers are masters; they only match if nothing has written to either since the copy or cutover')
      else
        @log.error('unexpected replication topology; see preflight')
        ok = false
      end
      ok = compare_dbsizes(primary, replica) && ok
      ok = sample_keys(primary, replica) && ok
      if ok
        @log.ok('verify passed')
        0
      else
        @log.error('verify FAILED')
        1
      end
    end

    # --- cutover ------------------------------------------------------------

    def cmd_cutover
      kind, = topology
      if kind == :reverse
        @log.info('already cut over (the source replicates the target); verifying')
        return cmd_verify
      end
      if @o[:mode] == 'copy'
        raise Error, "copy-mode cutover needs both servers to be masters (topology: #{kind})" unless kind == :split
      else
        raise Error, "cutover needs the target replicating the source (topology: #{kind}); run sync first" unless kind == :forward

        st = link_state(@src, @tgt)
        raise Error, "replication link is #{st[:link]} (syncing=#{st[:syncing]}); not cutting over" unless st[:link] == 'up' && !st[:syncing]

        @log.info("replication link up, lag #{st[:lag]} bytes")
      end
      switchover(from: @src, to: @tgt, copy: @o[:mode] == 'copy')
    end

    # --- rollback -----------------------------------------------------------

    def cmd_rollback
      kind, = topology
      case kind
      when :forward
        @log.info('not cut over: the target still replicates the source, so the apps should still be on the source. ' \
                  'Nothing to roll back. To abandon the migration, run REPLICAOF NO ONE on the target by hand.')
        0
      when :reverse
        st = link_state(@tgt, @src)
        if st[:link] == 'up' && !st[:syncing]
          @log.info('the source replicates the target: switching back without losing writes')
          return switchover(from: @tgt, to: @src)
        end
        unless @o[:accept_data_loss]
          raise Error, "reverse replication link is #{st[:link]}, so the source may be missing writes. " \
                       'Re-run with --accept-data-loss to promote the source anyway.'
        end
        @log.warn('promoting the source with reverse replication down; recent target writes are lost')
        mutate(@src, 'REPLICAOF', 'NO', 'ONE')
        after_rollback
      when :split
        unless @o[:accept_data_loss]
          raise Error, 'both servers are masters (cutover ran with --no-reverse or copy mode), so writes made on the ' \
                       'target since cutover are not on the source. Re-run with --accept-data-loss to go back anyway.'
        end
        @log.warn('writes made on the target since cutover stay only on the target')
        mutate(@src, 'CLIENT', 'UNPAUSE')
        after_rollback
      else
        raise Error, 'unexpected replication topology; see preflight'
      end
    end

    private

    def after_rollback
      return dry_done unless @o[:execute]

      @log.ok('source is a writable master again. Now revert the app flip and redeploy the apps.')
      0
    end

    # Moves writes from `from` to `to`. `to` must already replicate `from`
    # (or, with copy: true, both are masters and the data is copied while paused).
    def switchover(from:, to:, copy: false)
      to_ep = to.endpoint
      plan = [
        "#{from.name}: CLIENT PAUSE #{@o[:pause_ms]} WRITE (reads continue)",
        copy ? "copy every db #{from.name} -> #{to.name}, delete keys only on #{to.name}" : "wait until #{to.name} reaches #{from.name}'s replication offset",
        'compare DBSIZE for every db (abort and unpause on any difference)',
        copy ? nil : "#{to.name}: REPLICAOF NO ONE",
        @o[:reverse] ? "#{from.name}: REPLICAOF #{to_ep.replica_host} #{to_ep.replica_port} (reverse replication; late writes to #{from.name} get READONLY)" : nil,
        @o[:reverse] ? "#{from.name}: CLIENT UNPAUSE" : "#{from.name} stays paused until #{@o[:pause_ms]} ms pass, then accepts writes that are LOST",
        'verify'
      ].compact
      unless @o[:execute]
        plan.each_with_index { |step, i| @log.dry("step #{i + 1}: #{step}") }
        return dry_done
      end

      started = RedisMigrate.now
      mutate(from, 'CLIENT', 'PAUSE', @o[:pause_ms], 'WRITE')
      begin
        if copy
          (from.keyspace.keys | to.keyspace.keys).sort.each { |db| copy_db(from, to, db, prune: true) }
        else
          wait_for_offset(from, to)
        end
        raise Error, 'DBSIZE differs; aborting before promotion' unless compare_dbsizes(from, to, retries: 0)

        elapsed = ms_since(started)
        if elapsed >= @o[:pause_ms]
          raise Error, "took #{elapsed} ms, longer than the #{@o[:pause_ms]} ms pause, so writes may have slipped in. " \
                       'Raise --pause-ms and retry.'
        end
      rescue StandardError, Interrupt
        @log.error("aborting before promotion; unpausing #{from.name}. Nothing else changed.")
        from.call('CLIENT', 'UNPAUSE')
        raise
      end

      mutate(to, 'REPLICAOF', 'NO', 'ONE') unless copy
      role = to.info('replication')['role']
      raise Error, "#{to.name} is still #{role} after REPLICAOF NO ONE; #{from.name} is paused" unless role == 'master'

      @log.ok("#{to.name} is now the master")

      if @o[:reverse]
        set_masterauth(from, to_ep)
        mutate(from, 'REPLICAOF', to_ep.replica_host, to_ep.replica_port)
        mutate(from, 'CLIENT', 'UNPAUSE')
        @log.info("writes were paused for #{ms_since(started)} ms")
        begin
          wait_for_link(to, from, timeout: @o[:sync_timeout])
          @log.ok("reverse replication #{to.name} -> #{from.name} is up; rollback will not lose writes")
        rescue Error => e
          @log.warn("reverse replication is not up (#{e.message}); a rollback now would lose writes")
        end
      else
        @log.warn("#{from.name} stays paused for the rest of #{@o[:pause_ms]} ms and then accepts writes that will " \
                  "NOT reach #{to.name}. Flip the apps now.")
      end
      @log.info("NEXT: point the apps at #{to_ep.replica_host} (see the runbook)")
      cmd_verify
    end

    def copy_db(from, to, db, prune: false)
      from.select(db)
      to.select(db)
      cursor = '0'
      copied = skipped = 0
      loop do
        cursor, keys = from.call('SCAN', cursor, 'COUNT', @o[:batch])
        cursor = RedisMigrate.text(cursor)
        unless keys.empty?
          replies = from.pipeline(keys.flat_map { |k| [['PTTL', k], ['DUMP', k]] })
          restores = []
          keys.each_with_index do |key, i|
            ttl = replies[2 * i]
            payload = replies[(2 * i) + 1]
            if payload.nil? || payload.is_a?(CommandError) || ttl == -2
              skipped += 1
              next
            end
            restores << ['RESTORE', key, ttl.negative? ? 0 : ttl, payload, 'REPLACE']
          end
          failed = to.pipeline(restores).grep(CommandError)
          raise Error, "db#{db}: RESTORE failed for #{failed.size} key(s): #{failed.first.message}" if failed.any?

          copied += restores.size
        end
        break if cursor == '0'
      end
      deleted = prune ? prune_db(from, to, db) : 0
      @log.info("db#{db}: copied #{copied} keys, skipped #{skipped} expired, deleted #{deleted} keys only on #{to.name}")
    end

    def prune_db(from, to, db)
      from.select(db)
      to.select(db)
      cursor = '0'
      deleted = 0
      loop do
        cursor, keys = to.call('SCAN', cursor, 'COUNT', @o[:batch])
        cursor = RedisMigrate.text(cursor)
        unless keys.empty?
          exists = from.pipeline(keys.map { |k| ['EXISTS', k] })
          gone = keys.each_with_index.select { |_, i| exists[i].zero? }.map(&:first)
          to.call('DEL', *gone) unless gone.empty?
          deleted += gone.size
        end
        break if cursor == '0'
      end
      deleted
    end

    def compare_dbsizes(a, b, retries: 3)
      attempt = 0
      loop do
        dbs = (a.keyspace.keys | b.keyspace.keys).sort
        sizes = dbs.map { |db| [db, a.dbsize(db), b.dbsize(db)] }
        diffs = sizes.reject { |_, x, y| x == y }
        if diffs.empty? || attempt >= retries
          sizes.each do |db, x, y|
            line = "db#{db}: #{a.name}=#{x} #{b.name}=#{y}"
            x == y ? @log.ok(line) : @log.error("#{line} MISMATCH")
          end
          @log.info('no keys in either server') if sizes.empty?
          return diffs.empty?
        end
        attempt += 1
        @log.info("DBSIZE differs in #{diffs.size} db(s); rechecking (#{attempt}/#{retries})")
        sleep 1
      end
    end

    def sample_keys(primary, replica)
      checked = mismatches = 0
      primary.keyspace.sort.each do |db, stats|
        next if stats['keys'].zero?

        primary.select(db)
        replica.select(db)
        [@o[:samples], stats['keys']].min.times do
          key = primary.call('RANDOMKEY')
          next if key.nil?

          diff = compare_key(primary, replica, key)
          if diff
            sleep 0.5 # Sidekiq rewrites heartbeat and stats keys constantly; look twice.
            diff = compare_key(primary, replica, key)
          end
          checked += 1
          next unless diff

          mismatches += 1
          @log.error("db#{db} #{RedisMigrate.text(key).inspect}: #{diff}")
        end
      end
      line = "sampled #{checked} keys, #{mismatches} mismatch(es)"
      mismatches.zero? ? @log.ok(line) : @log.error(line)
      mismatches.zero?
    end

    def compare_key(a, b, key)
      type_a = RedisMigrate.text(a.call('TYPE', key))
      type_b = RedisMigrate.text(b.call('TYPE', key))
      return nil if type_a == 'none' # expired or deleted since RANDOMKEY
      return "type #{type_a} vs #{type_b}" unless type_a == type_b

      ttl_a = a.call('PTTL', key)
      ttl_b = b.call('PTTL', key)
      ttl_bad = ttl_a.negative? || ttl_b.negative? ? ttl_a != ttl_b : (ttl_a - ttl_b).abs > @o[:ttl_tolerance_ms]
      return "ttl #{ttl_a} ms vs #{ttl_b} ms" if ttl_bad

      sum_a = value_digest(a, key, type_a)
      sum_b = value_digest(b, key, type_b)
      sum_a == sum_b ? nil : "value differs (#{sum_a} vs #{sum_b})"
    end

    # A digest of the logical value, so different Redis versions' internal
    # encodings compare equal. Very large values compare by size only.
    def value_digest(conn, key, type)
      size_command = SIZE_COMMAND[type] or return "uncompared type #{type}"
      size = conn.call(size_command, key)
      return "size=#{size}" if size > @o[:max_compare_elements]

      value = case type
              when 'string' then conn.call('GET', key)
              when 'list' then conn.call('LRANGE', key, 0, -1)
              when 'set' then conn.call('SMEMBERS', key).sort
              when 'zset' then conn.call('ZRANGE', key, 0, -1, 'WITHSCORES')
              when 'hash' then conn.call('HGETALL', key).each_slice(2).sort
              when 'stream' then conn.call('XRANGE', key, '-', '+')
              end
      Digest::SHA256.hexdigest(Marshal.dump(value))[0, 16]
    end

    # :forward  target replicates source (after sync, before cutover)
    # :reverse  source replicates target (after cutover with reverse replication)
    # :split    both are masters
    # :other    anything else
    def topology
      s = @src.info('replication')
      t = @tgt.info('replication')
      kind = if t['role'] == 'slave' && replica_of?(t, @o[:source]) then :forward
             elsif s['role'] == 'slave' && replica_of?(s, @o[:target]) then :reverse
             elsif s['role'] == 'master' && t['role'] == 'master' then :split
             else :other
             end
      [kind, s, t]
    end

    def replica_of?(rep, endpoint)
      return false unless rep['master_port'].to_i == endpoint.replica_port

      [endpoint.replica_host, endpoint.host].any? { |h| same_host?(rep['master_host'], h) }
    end

    def same_host?(a, b)
      return true if a.to_s.casecmp?(b.to_s)

      (addresses(a) & addresses(b)).any?
    end

    def addresses(host)
      @addresses ||= {}
      @addresses[host] ||= begin
        Resolv.getaddresses(host.to_s)
      rescue StandardError
        []
      end
    end

    # Read the primary first: if writes land between the two reads, the replica
    # looks ahead (lag <= 0) rather than behind.
    def link_state(primary, replica)
      p = primary.info('replication')
      r = replica.info('replication')
      primary_offset = p['master_repl_offset'].to_i
      replica_offset = r['slave_repl_offset'].to_i
      { link: r['master_link_status'], syncing: r['master_sync_in_progress'] == '1',
        primary_offset: primary_offset, replica_offset: replica_offset,
        lag: primary_offset - replica_offset }
    end

    def wait_for_link(primary, replica, timeout:)
      deadline = RedisMigrate.now + timeout
      last_report = 0
      loop do
        st = link_state(primary, replica)
        return st if st[:link] == 'up' && !st[:syncing] && st[:lag] <= @o[:max_lag]

        if RedisMigrate.now - last_report >= 5
          @log.info("waiting: #{primary.name} -> #{replica.name} link=#{st[:link]} syncing=#{st[:syncing]} lag=#{st[:lag]} bytes")
          last_report = RedisMigrate.now
        end
        if RedisMigrate.now > deadline
          raise Error, "#{replica.name} not in sync with #{primary.name} after #{timeout}s " \
                       "(link=#{st[:link]}, syncing=#{st[:syncing]}, lag=#{st[:lag]} bytes)"
        end
        sleep 1
      end
    end

    # During CLIENT PAUSE WRITE the primary's offset stops moving, so this
    # should finish in milliseconds.
    def wait_for_offset(primary, replica)
      deadline = RedisMigrate.now + (@o[:pause_ms] / 2000.0)
      loop do
        st = link_state(primary, replica)
        if st[:link] == 'up' && st[:lag] <= 0
          @log.ok("#{replica.name} caught up at offset #{st[:replica_offset]}")
          return
        end
        raise Error, "#{replica.name} still #{st[:lag]} bytes behind (link #{st[:link]})" if RedisMigrate.now > deadline

        sleep 0.05
      end
    end

    def set_masterauth(replica, primary_endpoint)
      return unless primary_endpoint.password

      mutate(replica, 'CONFIG', 'SET', 'masteruser', primary_endpoint.username) if primary_endpoint.username
      mutate(replica, 'CONFIG', 'SET', 'masterauth', primary_endpoint.password)
    end

    def mutate(conn, *args)
      shown = conn.redact(args).join(' ')
      unless @o[:execute]
        @log.dry("#{conn.name}: would run #{shown}")
        return nil
      end
      @log.info("#{conn.name}: #{shown}")
      conn.call(*args)
    end

    def total_keys(conn)
      conn.keyspace.values.sum { |s| s['keys'] }
    end

    def client_summary(conn)
      me = conn.call('CLIENT', 'ID')
      clients = RedisMigrate.text(conn.call('CLIENT', 'LIST')).each_line.map do |line|
        line.split.to_h { |kv| kv.split('=', 2) }
      end
      clients.reject! { |c| c['id'].to_i == me }
      @log.info("#{conn.name}: #{clients.size} other client connection(s)")
      clients.group_by { |c| [c['addr'].to_s.rpartition(':').first, c['db']] }.sort.each do |(ip, db), group|
        names = group.map { |c| c['name'] }.reject { |n| n.nil? || n.empty? }.uniq
        cmds = group.map { |c| c['cmd'] }.uniq.first(6)
        replica = group.any? { |c| c['flags'].to_s.include?('S') } ? ' REPLICA' : ''
        @log.info("#{conn.name}:   #{ip} (#{reverse_dns(ip)}) db=#{db} conns=#{group.size}#{replica} " \
                  "names=#{names.join(',')} cmds=#{cmds.join(',')}")
      end
    end

    def reverse_dns(ip)
      @rdns ||= Resolv::DNS.new.tap { |d| d.timeouts = 2 }
      @rdns.getname(ip).to_s
    rescue StandardError
      '?'
    end

    def ms_since(started)
      ((RedisMigrate.now - started) * 1000).round
    end

    def dry_done
      @log.dry('dry run: nothing was changed. Re-run with --execute to do it.')
      0
    end
  end

  COMMANDS = %w[preflight sync verify cutover rollback].freeze

  def self.parse_addr(value, default_port)
    host, port = value.split(':', 2)
    [host, (port || default_port).to_i]
  end

  def self.endpoint(name, prefix, default_host)
    host = ENV.fetch("#{prefix}_REDIS_HOST", default_host)
    port = ENV.fetch("#{prefix}_REDIS_PORT", '6379').to_i
    replica_host, replica_port = parse_addr(ENV.fetch("#{prefix}_REPLICA_ADDR", "#{host}:#{port}"), port)
    Endpoint.new(name: name, host: host, port: port,
                 username: ENV.fetch("#{prefix}_REDIS_USERNAME", nil),
                 password: ENV.fetch("#{prefix}_REDIS_PASSWORD", nil).then { |p| p.nil? || p.empty? ? nil : p },
                 tls: ENV.fetch("#{prefix}_REDIS_TLS", '') == '1',
                 replica_host: replica_host, replica_port: replica_port)
  end

  def self.parse(argv)
    o = {
      source: endpoint('source', 'SOURCE', 'lib-redis-staging1.princeton.edu'),
      target: endpoint('target', 'TARGET', 'nomad-redis-client-staging1.lib.princeton.edu'),
      execute: false, mode: 'replicate', samples: 200, pause_ms: 30_000,
      sync_timeout: 900, verify_timeout: 60, timeout: 10, max_lag: 0,
      ttl_tolerance_ms: 5_000, batch: 500, max_compare_elements: 100_000,
      reverse: true, force: false, accept_data_loss: false, log: ENV.fetch('MIGRATE_LOG', nil)
    }
    # The replica address defaults to the connect address, unless it was given
    # with --*-replica-addr or *_REPLICA_ADDR (in any order). Use that when you
    # connect through an SSH tunnel: the servers replicate directly.
    replica_given = { source: ENV.key?('SOURCE_REPLICA_ADDR'), target: ENV.key?('TARGET_REPLICA_ADDR') }
    parser = OptionParser.new do |op|
      op.banner = "Usage: #{File.basename($PROGRAM_NAME)} [options] {#{COMMANDS.join('|')}}"
      op.separator ''
      op.separator 'Passwords come only from the environment, never flags: SOURCE_REDIS_PASSWORD,'
      op.separator 'TARGET_REDIS_PASSWORD (and *_REDIS_USERNAME). Also SOURCE_/TARGET_REDIS_HOST,'
      op.separator '*_REDIS_PORT, *_REDIS_TLS=1, *_REPLICA_ADDR and MIGRATE_LOG.'
      op.separator ''
      op.on('--source HOST[:PORT]', 'default lib-redis-staging1.princeton.edu:6379') do |v|
        o[:source].host, o[:source].port = parse_addr(v, 6379)
      end
      op.on('--target HOST[:PORT]', 'default nomad-redis-client-staging1.lib.princeton.edu:6379') do |v|
        o[:target].host, o[:target].port = parse_addr(v, 6379)
      end
      op.on('--source-replica-addr HOST[:PORT]', 'address the target uses to replicate from the source') do |v|
        o[:source].replica_host, o[:source].replica_port = parse_addr(v, 6379)
        replica_given[:source] = true
      end
      op.on('--target-replica-addr HOST[:PORT]', 'address the source uses to replicate from the target') do |v|
        o[:target].replica_host, o[:target].replica_port = parse_addr(v, 6379)
        replica_given[:target] = true
      end
      op.on('--source-tls', 'TLS to the source') { o[:source].tls = true }
      op.on('--target-tls', 'TLS to the target') { o[:target].tls = true }
      op.on('--execute', 'make changes (default is a dry run)') { o[:execute] = true }
      op.on('--mode MODE', %w[replicate copy], 'replicate (default) or copy (DUMP/RESTORE fallback)') { |v| o[:mode] = v }
      op.on('--samples N', Integer, "keys to compare per db (default #{o[:samples]})") { |v| o[:samples] = v }
      op.on('--pause-ms MS', Integer, "CLIENT PAUSE WRITE length at cutover (default #{o[:pause_ms]})") { |v| o[:pause_ms] = v }
      op.on('--sync-timeout SECS', Integer, "wait for replication (default #{o[:sync_timeout]})") { |v| o[:sync_timeout] = v }
      op.on('--verify-timeout SECS', Integer, "wait for the link in verify (default #{o[:verify_timeout]})") { |v| o[:verify_timeout] = v }
      op.on('--max-lag BYTES', Integer, "replication lag still counted as in sync (default #{o[:max_lag]})") { |v| o[:max_lag] = v }
      op.on('--ttl-tolerance-ms MS', Integer, "allowed TTL difference (default #{o[:ttl_tolerance_ms]})") { |v| o[:ttl_tolerance_ms] = v }
      op.on('--batch N', Integer, "SCAN COUNT in copy mode (default #{o[:batch]})") { |v| o[:batch] = v }
      op.on('--timeout SECS', Integer, "socket timeout (default #{o[:timeout]})") { |v| o[:timeout] = v }
      op.on('--[no-]reverse', 'after cutover, make the old server replicate the new one (default on)') { |v| o[:reverse] = v }
      op.on('--force', 'sync: let REPLICAOF delete keys already on the target') { o[:force] = true }
      op.on('--accept-data-loss', 'rollback: go back even though post-cutover writes are lost') { o[:accept_data_loss] = true }
      op.on('--log FILE', 'also append log lines to FILE') { |v| o[:log] = v }
      op.on('-h', '--help') do
        puts op
        exit 0
      end
    end
    rest = parser.parse(argv)
    %i[source target].each do |side|
      next if replica_given[side]

      o[side].replica_host = o[side].host
      o[side].replica_port = o[side].port
    end
    command = rest.shift
    unless COMMANDS.include?(command) && rest.empty?
      warn parser
      exit 2
    end
    [o, command]
  end

  def self.main(argv)
    opts, command = parse(argv)
    log = Log.new(opts[:log])
    begin
      Migrator.new(opts, log).run(command)
    rescue Error => e
      log.error(e.message)
      1
    rescue Interrupt
      log.error('interrupted')
      130
    end
  rescue OptionParser::ParseError => e
    warn e.message
    2
  end
end

exit RedisMigrate.main(ARGV) if $PROGRAM_NAME == __FILE__
