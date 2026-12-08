#!/usr/bin/ruby

require 'colorize'
require 'concurrent'
require 'ipaddr'
require 'public_suffix'
require 'resolv'
require 'set'

class ChinaListDNS < Resolv::DNS
    class InterfaceError < StandardError
    end

    class NXDomainConfig < Resolv::DNS::Config
        def resolv(name)
            nxdomain = nil
            super do |*query|
                nxdomain = nil
                yield(*query)
            rescue NXDomain => error
                nxdomain = error
                raise
            end
            raise nxdomain if nxdomain
        end
    end

    class BoundUDP < Resolv::DNS::Requester::UnconnectedUDP
        def initialize(nameservers, interface)
            super(*nameservers)
            lazy_initialize
            @socks.each { |socket| ChinaListDNS.bind_interface(socket, interface) }
        rescue StandardError
            close
            raise
        end
    end

    class BoundTCP < Resolv::DNS::Requester::TCP
        def initialize(host, port, interface)
            @host = host
            @port = port
            @senders = {}
            address = ChinaListDNS.numeric_address(host, port)
            socket = Socket.new(address.afamily, Socket::SOCK_STREAM)
            ChinaListDNS.bind_interface(socket, interface)
            socket.connect(address)
            @socks = [socket]
        rescue StandardError
            socket&.close
            raise
        end
    end

    private_constant :NXDomainConfig, :BoundUDP, :BoundTCP

    def self.numeric_address(host, port = nil)
        Addrinfo.getaddrinfo(host, port, nil, :STREAM, 0, Socket::AI_NUMERICHOST).first
    end

    def self.bind_interface(socket, interface)
        unless Socket.const_defined?(:SO_BINDTODEVICE)
            raise InterfaceError, 'DNS interface binding requires SO_BINDTODEVICE'
        end

        socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_BINDTODEVICE, interface + "\0")
    rescue SystemCallError => error
        raise InterfaceError, "Could not bind DNS socket to #{interface.inspect} (#{error.message})"
    end

    def initialize(config = nil, interface: nil, detect_nxdomain: true, **config_options)
        config = config_options unless config_options.empty?
        super(config)
        @interface = interface
        @config = NXDomainConfig.new(config) if detect_nxdomain
    end

    private

    def make_udp_requester
        return super unless @interface

        nameservers = @config.nameserver_port
        nameservers.each { |host, port| ChinaListDNS.numeric_address(host, port) }
        BoundUDP.new(nameservers, @interface)
    end

    def make_tcp_requester(host, port)
        return super unless @interface

        BoundTCP.new(host, port, @interface)
    rescue Errno::ECONNREFUSED
        raise unless @interface

        raise Resolv::ResolvTimeout
    end
end

class ChinaListVerify
    def initialize(
        dns=nil,
        interface: nil,
        whitelist_file: "ns-whitelist.txt",
        blacklist_file: "ns-blacklist.txt",
        cdnlist_file: "cdn-testlist.txt",
        chnroutes_file: "/usr/share/china-operator-ip/china.txt"
    )
        @dns = dns
        @interface = interface
        if @interface
            unless Socket.getifaddrs.any? { |address| address.name == @interface }
                raise ChinaListDNS::InterfaceError, "Unknown DNS interface #{@interface.inspect}"
            end

            UDPSocket.open { |socket| ChinaListDNS.bind_interface(socket, @interface) }
            if @dns
                @dns = nameserver_addresses(@dns)
                if @dns.empty?
                    raise ChinaListDNS::InterfaceError, "Could not resolve DNS server #{dns.inspect} through #{@interface.inspect}"
                end
            end
        end
        @whitelist = load_list whitelist_file
        @blacklist = load_list blacklist_file
        @cdnlist = load_list cdnlist_file
        @tld_ns = Concurrent::Hash.new

        begin
            @chnroutes = load_list(chnroutes_file).map { |line| IPAddr.new line }
        rescue Errno::ENOENT
            puts "Failed to load chnroutes, CDN check disabled".red
            @chnroutes = nil
        end
    end

    def load_list(filename)
        File.readlines(filename).each do |line|
            line if !line.chomp!.empty? and !line.start_with?("#")
        end
    end

    def test_cn_ip(domain, response: nil)
        if @chnroutes == nil
            raise "chnroutes not loaded"
        end

        answers = resolve(domain, 'A')

        if response != nil && !response.empty?
            answers += response.filter_map { |n, r| r if n.to_s == domain && r.class == Resolv::DNS::Resource::IN::A }
        end

        answers.each do |answer|
            answer = IPAddr.new answer.address.to_s
            if @chnroutes.any? { |range| range.include? answer }
                return true
            end
        end

        return false
    end

    def resolve(domain, rdtype="A", server: nil, with_glue: false, detect_nxdomain: false)
        rdtype = Kernel.const_get("Resolv::DNS::Resource::IN::#{rdtype}")
        begin
            server = nil if @interface && server == []
            if @interface && server
                server = nameserver_addresses(server, @dns)
                return with_glue ? [[], []] : [] if server.empty?
            end
            server ||= @dns
            config = { nameserver: Array(server) } if server
            resolver = ChinaListDNS.new(config, interface: @interface, detect_nxdomain: detect_nxdomain)
            if !with_glue
                return resolver.getresources(domain, rdtype)
            else
                # Workaround for https://github.com/ruby/resolv/issues/27
                result = []
                glue = []
                n0 = Resolv::DNS::Name.create domain
                resolver.fetch_resource(domain, rdtype) {|reply, reply_name|
                    reply.each_resource {|n, ttl, data|
                        if n0 == n && data.is_a?(rdtype)
                            result << data
                        else
                            glue << [n, data]
                        end
                    }
                }
                return result, glue
            end
        rescue ChinaListDNS::InterfaceError
            raise
        rescue StandardError => error
            raise if detect_nxdomain && error.is_a?(Resolv::DNS::Config::NXDomain)

            if !with_glue
                return []
            else
                return [], []
            end
        end
    end

    private def nameserver_addresses(servers, bootstrap_servers = nil)
        Array(servers).flat_map do |host|
            ChinaListDNS.numeric_address(host).ip_address
        rescue SocketError
            config = { nameserver: bootstrap_servers } if bootstrap_servers
            resolver = ChinaListDNS.new(config, interface: @interface, detect_nxdomain: false)
            resolver.getaddresses(host).map(&:to_s)
        end
    end

    def get_ns_for_tld(tld)
        if !@tld_ns.has_key? tld
            answers = resolve(tld + ".", "NS")
            results = []
            answers.each do |answer|
                ips = resolve answer.name.to_s
                ips.each do |ip|
                    results << ip.address.to_s
                end
            end
            @tld_ns[tld] = results
        end

        @tld_ns[tld]
    end

    def check_whitelist(nameservers)
        @whitelist.each { |pattern| nameservers.each {|ns| return pattern if ns.end_with? pattern }}
        nil
    end

    def check_blacklist(nameservers)
        @blacklist.each { |pattern| nameservers.each {|ns| return pattern if ns.end_with? pattern }}
        nil
    end

    def check_cdnlist(domain)
        test_cn_ip domain
    end

    def check_domain(domain, enable_cdnlist: true)
        nameservers = Set[]
        nxdomain = false
        begin
            tld_ns = get_ns_for_tld(PublicSuffix.parse(domain, ignore_private: true).tld)
        rescue PublicSuffix::DomainNotAllowed, PublicSuffix::DomainInvalid
            yield nil, "Invalid domain #{domain}"
            return nil
        end
        begin
            response, glue = self.resolve(
                domain + ".",
                'NS',
                server: tld_ns,
                with_glue: true,
                detect_nxdomain: !tld_ns.empty?
            )
        rescue Resolv::DNS::Config::NXDomain
            nxdomain = true
            response, glue = [], []
        end
        response.each do |rdata|
            begin
                nameserver = rdata.name.to_s
                if PublicSuffix.valid?(nameserver, ignore_private: true)
                    nameservers << nameserver
                end

                if result = check_whitelist(nameservers)
                    yield true, "NS Whitelist #{result} matched for domain #{domain}" if block_given?
                    return true
                end
            rescue NoMethodError => e
                puts "Ignoring error: #{e}"
            end
        end

        nameservers.clone.each do |nameserver|
            response = self.resolve(
                domain + ".",
                'NS',
                server: nameserver,
            )
            response.each do |rdata|
                begin
                    nameserver = rdata.name.to_s
                    if PublicSuffix.valid?(nameserver, ignore_private: true)
                        nameservers << nameserver
                    end

                    if result = check_whitelist(nameservers)
                        yield true, "NS Whitelist #{result} matched for domain #{domain}" if block_given?
                        return true
                    end
                rescue NoMethodError => e
                    puts "Ignoring error: #{e}"
                end
            end
        end

        if enable_cdnlist
            @cdnlist.each do |testdomain|
                if testdomain == domain or testdomain.end_with? "." + domain
                    if result = check_cdnlist(testdomain)
                        yield true, "CDN List matched (#{testdomain}) and verified #{result} for domain #{domain}" if block_given?
                        return true
                    end
                end
            end

            # Assuming CDNList for non-TLDs
            if domain.count(".") > 1 and PublicSuffix.domain(domain, ignore_private: true) != domain
                if result = check_cdnlist(domain)
                    yield true, "CDN List matched and verified #{result} for domain #{domain}" if block_given?
                    return true if result
                end
            end
        end

        if nxdomain
            begin
                self.resolve(domain + ".", 'A', detect_nxdomain: true)
            rescue Resolv::DNS::Config::NXDomain
                yield false, "NXDOMAIN found for domain #{domain}" if block_given?
                return false
            end
        end

        if result = check_blacklist(nameservers)
            yield false, "NS Blacklist #{result} matched for domain #{domain}" if block_given?
            return false
        end

        nameservers.each do |nameserver|
            if result = test_cn_ip(nameserver, response: glue)
                yield true, "NS #{nameserver} verified #{result} for domain #{domain}" if block_given?
                return true
            end
        end

        if !nameservers.empty?
            yield false, "NS (#{nameservers.join(", ")}) not verified for domain #{domain}" if block_given?
            return false
        else
            yield nil, "Failed to get correct name server for domain #{domain}" if block_given?
            return nil
        end
    end

    def check_domain_verbose(domain, show_green: false, **kwargs)
        check_domain(domain, **kwargs) do |result, message|
            if result == true
                puts message.green if show_green
            elsif result == false
                puts message.red
            else
                puts message.yellow
            end
        end
    end

    def check_domain_list(domain_list, sample: 30, show_green: false, jobs: Concurrent.processor_count)
        domains = load_list domain_list
        if sample > 0
            domains = domains.sample(sample)
        else
            domains.shuffle!
        end
        pool = Concurrent::FixedThreadPool.new(jobs)
        interface_error = Concurrent::AtomicReference.new
        domains.each do |domain|
            pool.post do
                next if interface_error.get

                if check_domain_verbose(domain, show_green: show_green)
                    yield domain if block_given?
                end
            rescue ChinaListDNS::InterfaceError => error
                interface_error.compare_and_set(nil, error)
            end
        end
        pool.shutdown
        pool.wait_for_termination.tap do
            error = interface_error.get
            raise error if error
        end
    end
end

# Operates on the raw file to preserve commented out lines
def CheckRedundant(lines, disabled_lines, domain)
    new_line = "server=/#{domain}/114.114.114.114\n"
    disabled_line = "#server=/#{domain}/114.114.114.114"
    if lines.include? new_line
        puts "Domain already exists: #{domain}"
        return false
    elsif disabled_lines.any? { |line| line.start_with? disabled_line }
        puts "Domain already disabled: #{domain}"
        return false
    else
        # Check for duplicates
        test_domain = domain
        while test_domain.include? '.'
            test_domain = test_domain.partition('.').last
            _new_line = "server=/#{test_domain}/114.114.114.114\n"
            _disabled_line = "#server=/#{test_domain}/114.114.114.114"
            if lines.include? _new_line 
                puts "Redundant domain already exists: #{test_domain}"
                return false
            elsif disabled_lines.any? { |line| line.start_with? _disabled_line }
                puts "Redundant domain already disabled: #{test_domain}"
                return false
            end
        end
    end
    return new_line
end

if __FILE__ == $0
    require 'optparse'
    require 'ostruct'

    options = OpenStruct.new
    options.file = "accelerated-domains.china.raw.txt"
    options.sample = 0
    options.verbose = false
    options.domain = nil
    options.dns = nil
    OptionParser.new do |opts|
        opts.banner = 'A simple verify library for dnsmasq-china-list'

        opts.on("-f", "--file FILE", "File to check") do |f|
            options.file = f
        end

        opts.on("-s", "--sample SAMPLE", Integer, "Verify only a limited sample. Pass 0 to example all entries") do |s|
            options.sample = s
        end

        opts.on("-v", "--[no-]verbose", "Show green results") do |v|
            options.verbose = v
        end

        opts.on("-d", "--domain DOMAIN", "Verify a domain instead of checking a list. Will ignore the other list options.") do |d|
            options.domain = d
        end

        opts.on("-D", "--dns DNS", "Specify a DNS server to use instead of the system default one.") do |d|
            options.dns = d
        end

        opts.on("-i", "--interface INTERFACE", "Send DNS requests through this network interface (Linux).") do |interface|
            options.interface = interface
        end

        opts.on_tail("-h", "--help", "Show this message") do
            puts opts
            exit
        end
    end.parse!

    begin
        v = ChinaListVerify.new(options.dns, interface: options.interface)

        if options.domain
            exit v.check_domain_verbose(options.domain, show_green: options.verbose) == true
        else
            v.check_domain_list(options.file, sample: options.sample, show_green: options.verbose)
        end
    rescue ChinaListDNS::InterfaceError => error
        abort error.message
    end
end
