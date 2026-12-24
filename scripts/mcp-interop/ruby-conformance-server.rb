# frozen_string_literal: true

# Runs the ruby-sdk conformance server (conformance/server.rb) the way its `start` does,
# but on 127.0.0.1 with a chosen Puma thread count, so a stress run is not limited by Puma's default pool.
# usage (in the SDK checkout): bundle exec ruby ruby-conformance-server.rb PORT MAX_THREADS
port = Integer(ARGV[0] || 9292)
threads = Integer(ARGV[1] || 32)
require File.join(Dir.pwd, "conformance/server")

s = Conformance::Server.new(port: port)
server = s.send(:build_server)
transport = MCP::Server::Transports::StreamableHTTPTransport.new(server, event_store: InMemoryEventStore.new, retry_interval: 100)
s.send(:configure_handlers, server)
app = s.send(:build_rack_app, transport)
$stdout.puts("ruby conformance server pid #{Process.pid} on 127.0.0.1:#{port}, puma threads 1:#{threads}, mcp #{MCP::VERSION}")
$stdout.flush
Rackup::Handler.get("puma").run(app, Port: port, Host: "127.0.0.1", Silent: true, Threads: "1:#{threads}")
