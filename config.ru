STDOUT.sync = true
logfile = File.join(__dir__, 'log', 'error.log')

# --- CONSTANTS ---
PID_FILE_NAME  = ".overmind-puma-proxy.pid"
SOCK_FILE_NAME = ".overmind.sock"
LOCK_FILE_NAME = ".overmind-puma-proxy.lock"
# -----------------

begin
  ENV['BUNDLE_GEMFILE'] ||= File.join(__dir__, 'Gemfile')
  require 'bundler/setup'

  require 'net/http'
  require 'socket'
  require 'timeout'
  require 'digest'
  require 'rack'

  class UniversalAutoProxy
    CODE_ROOT = File.expand_path(__dir__ , '..')
    TLD = '.test'
    LOG_FILE = File.join(__dir__, 'tmp', 'error.log')

    def log(msg, type="INFO")
      timestamp = Time.now.strftime('%H:%M:%S')
      text = "[#{timestamp}] [#{type}] #{msg}"
      puts text
      File.open(LOG_FILE, 'a') { |f| f.puts text; f.flush }
    end

    def call(env)
      request = Rack::Request.new(env)
      host = request.host

      project_path, display_name = find_project_path(host)
      unless project_path && Dir.exist?(project_path)
        return [404, { 'content-type' => 'text/plain' }, ["Project not found: #{display_name} (#{host}) with path \"#{project_path}\""]]
      end

      port = nil
      overmind_socket = SOCK_FILE_NAME

      env_file = File.join(project_path, '.overmind.env')
      if File.exist?(env_file)
        File.readlines(env_file).each do |line|
          if line.match(/^PORT\s*=\s*(\d+)/)
            port = $1.to_i
          elsif line.match(/^OVERMIND_SOCKET\s*=\s*['"]?([^'"\s]+)['"]?/)
            overmind_socket = $1
          end
        end
      end

      if port.nil?
        ['Procfile.dev', 'Procfile'].each do |file|
          pf = File.join(project_path, file)
          next unless File.exist?(pf)
          
          content = File.read(pf)
          break if content.include?('$PORT') || content.include?('${PORT}')

          if content.match(/(?:-p|--port|PORT=)\s*(\d+)/)
            port = $1.to_i
            break
          end
        end
      end

      if port.nil?
        port_file = File.join(project_path, '.overmind.port')
        port = if File.exist?(port_file) && (p = File.read(port_file).strip.to_i) > 0
                 p
               else
                 get_stable_port(display_name)
               end
      end

      # 1. Fast Path
      unless port_open?(port, timeout: 0.05)
        # 2. Slow Path
        File.open(File.join(project_path, LOCK_FILE_NAME), File::RDWR|File::CREAT, 0644) do |lock_file|
          lock_file.flock(File::LOCK_EX)
          begin
             unless port_open?(port, timeout: 0.1)
                restart_overmind(project_path, port, overmind_socket)
             end
          ensure
            lock_file.flock(File::LOCK_UN)
          end
        end
      end

      if env['HTTP_CONNECTION'] =~ /Upgrade/i && env['HTTP_UPGRADE'] =~ /websocket/i
        proxy_websocket(env, port)
      else
        proxy_http(env, port)
      end

    rescue => e
      log("CRITICAL ROUTER CRASH: #{e.message}\n#{e.backtrace.first(10).join("\n")}", "CRITICAL")
      [500, {'content-type' => 'text/plain'}, ["Proxy Script Crashed. Check #{LOG_FILE}"]]
    end

    private

    # --- HTTP PROXY ---
    def proxy_http(env, port)
      request = Rack::Request.new(env)
      method = request.request_method
      path = request.fullpath

      headers = {}
      env.each do |k, v|
        next unless k.start_with?('HTTP_') || k == 'CONTENT_TYPE'
        key = k.sub(/^HTTP_/, '').split('_').map(&:capitalize).join('-')

        # [FIX] Filter Host/Origin/Referer so we can spoof them below
        # next if key =~ /^(Host|Origin|Referer|Accept-Encoding)$/i
        next if key =~ /^(Accept-Encoding)$/i
        headers[key] = v
      end

      # [FIX] Spoof Metro/Expo Security Checks
      # Metro expects requests to come from localhost.
      # headers['Host']    = "127.0.0.1:#{port}"
      # headers['Origin']  = "http://127.0.0.1:#{port}"
      # headers['Referer'] = "http://127.0.0.1:#{port}#{path}"

      # Still pass original IP so Rails apps know the real client info
      headers['X-Forwarded-For'] = request.ip
      headers['X-Forwarded-Host'] = request.host # The .test domain
      headers['X-Forwarded-Proto'] = env['rack.url_scheme']

      uri = URI("http://127.0.0.1:#{port}#{path}")

      Net::HTTP.start(uri.host, uri.port) do |http|
        body_stream = request.body.read
        request.body.rewind

        response = case method
                   when 'GET'    then http.get(uri.request_uri, headers)
                   when 'POST'   then http.post(uri.request_uri, body_stream, headers)
                   when 'PUT'    then http.put(uri.request_uri, body_stream, headers)
                   when 'DELETE' then http.delete(uri.request_uri, headers)
                   when 'PATCH'  then http.patch(uri.request_uri, body_stream, headers)
                   else http.send_request(method, uri.request_uri, body_stream, headers)
                   end

        rack_headers = {}
        response.each_header do |k, v|
          next if k =~ /^(connection|transfer-encoding|keep-alive|content-length|content-encoding)$/i
          rack_headers[k] = v
        end

        rack_headers['access-control-allow-origin'] = "*"

        raw_body = response.body || ""

        if response.code.to_i >= 500
          log("UPSTREAM ERROR (#{response.code}) on #{uri}: \nBody snippet: #{raw_body.byteslice(0, 500)}", "ERROR")
        end

        if path.match?(/\.bundle|\.js/)
          # Regex matches "http://localhost:PORT" or "http://127.0.0.1:PORT"
          raw_body.gsub!(%r{sourceMappingURL=(?:https?:)?\/\/(?:localhost|127\.0\.0\.1):\d+}, 'sourceMappingURL=')
        end

        is_static_asset = path =~ /\.(js|css|png|jpg|jpeg|gif|svg|ttf|woff|woff2|ico)(\?.*)?$/i
        is_hot_update = path =~ /(\.hot-update\.json|hot-update\.js)/

        if response.code == '200' && is_static_asset && !is_hot_update
          etag = %("#{Digest::MD5.hexdigest(raw_body)}")
          rack_headers['ETag'] = etag

          if env['HTTP_IF_NONE_MATCH'] == etag
            return [304, {}, []]
          end
          rack_headers['Cache-Control'] = 'public, no-cache'
        end

        begin
          raw_body.force_encoding("BINARY")
        rescue => e
          log("ENCODING ERROR on #{uri}: #{e.message}", "ERROR")
        end

        [response.code.to_i, rack_headers, [raw_body]]
      end
    rescue => e
      log("PROXY FAILED on #{path}: #{e.message}\n#{e.backtrace.first(5).join("\n")}", "ERROR")
      [500, {'content-type' => 'text/plain'}, ["Internal Proxy Error: #{e.message}"]]
    end

    # --- WEBSOCKET PROXY ---
    def proxy_websocket(env, port)
      server_socket = TCPSocket.new('127.0.0.1', port)

      path = env['PATH_INFO']
      path = "/" if path.to_s.empty?
      qs = env['QUERY_STRING'].to_s
      path << "?#{qs}" unless qs.empty?

      request_line = "#{env['REQUEST_METHOD']} #{path} HTTP/1.1\r\n"

      headers = ""
      env.each do |k, v|
        next unless k.start_with?('HTTP_')
        next if k.start_with?('HTTP_RACK_')
        key = k.sub(/^HTTP_/, '').split('_').map(&:capitalize).join('-')

        # [FIX] Spoof Host/Origin for WS as well
        next if key =~ /^(Host|Origin)$/i

        headers << "#{key}: #{v}\r\n"
      end

      # Inject spoofed headers
      headers << "Host: 127.0.0.1:#{port}\r\n"
      headers << "Origin: http://127.0.0.1:#{port}\r\n"
      headers << "\r\n"

      server_socket.write(request_line)
      server_socket.write(headers)

      env['rack.hijack'].call
      client_socket = env['rack.hijack_io']

      pipe = proc do |src, dst|
        begin
          loop do
            data = src.readpartial(16384)
            dst.write(data)
          end
        rescue EOFError, Errno::ECONNRESET, Errno::EPIPE, IOError, Errno::EBADF
          # Closed
        ensure
          src.close rescue nil
          dst.close rescue nil
        end
      end

      Thread.new { pipe.call(client_socket, server_socket) }
      Thread.new { pipe.call(server_socket, client_socket) }

      [200, {}, []]
    rescue => e
      log("WS PROXY ERROR: #{e.message}", "ERROR")
      [502, {}, ["WS Proxy Error"]]
    end

    # --- OVERMIND MGMT ---
    def restart_overmind(path, port, overmind_socket)
      kill_stale_process(path)
      delete_socket_file(path, overmind_socket)

      cmd = ["overmind", "start", "-p", port.to_s]
      pid = Process.spawn(
        { "PORT" => port.to_s },
        *cmd,
        chdir: path,
        out: File::NULL, err: File::NULL,
        pgroup: true
      )
      Process.detach(pid)
      File.write(File.join(path, PID_FILE_NAME), pid.to_s)
      wait_for_port(port, retries: 150)
    end

    def kill_stale_process(path)
      pid_file = File.join(path, PID_FILE_NAME)
      return unless File.exist?(pid_file)
      pid = File.read(pid_file).to_i
      return if pid <= 0
      begin
        Process.kill('TERM', pid)
        5.times { break unless process_running?(pid); sleep 0.1 }
        Process.kill('KILL', pid) if process_running?(pid)
      rescue Errno::ESRCH; end
      File.delete(pid_file)
    end

    def process_running?(pid)
      Process.kill(0, pid); true
    rescue Errno::ESRCH; false; rescue Errno::EPERM; true
    end

    def delete_socket_file(path, overmind_socket = SOCK_FILE_NAME)
      sock_file = File.expand_path(overmind_socket, path)
      File.delete(sock_file) if File.exist?(sock_file)
    end

    def wait_for_port(port, retries: 100)
      retries.times { return if port_open?(port); sleep 0.2 }
      raise "App timed out booting on port #{port}"
    end

    def port_open?(port, timeout: 0.2)
      Timeout.timeout(timeout) { TCPSocket.new('127.0.0.1', port).close; true }
    rescue; false
    end

    def find_project_path(host)
      clean_name = host.gsub(/#{Regexp.escape(TLD)}$/, '').gsub('local', '')
      parts = clean_name.split('.')
      [ File.join(CODE_ROOT, *parts), File.join(CODE_ROOT, *parts.reverse), File.join(CODE_ROOT, clean_name) ].each do |p|
        puts [p, clean_name]
        return [p, clean_name] if Dir.exist?(p)
      end
      [nil, clean_name]
    end

    def get_stable_port(name)
      hash = Digest::SHA256.hexdigest(name).to_i(16)
      10000 + (hash % 10000)
    end
  end

  run UniversalAutoProxy.new
rescue Exception => e
  File.open(logfile, 'a') { |f| f.puts "FATAL LOAD ERROR: #{e.message}\n#{e.backtrace.join("\n")}"; f.flush }
  raise e
end
