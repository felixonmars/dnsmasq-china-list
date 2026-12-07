require_relative '../verify'

let (:verifier) do
    ChinaListVerify.new(
        whitelist_file: File::NULL,
        blacklist_file: File::NULL,
        cdnlist_file: File::NULL,
        chnroutes_file: File::NULL
    )
end

it 'should preserve only NXDOMAIN from DNS replies' do
    codes = Resolv::DNS::RCode
    socket = UDPSocket.new
    socket.bind('127.0.0.1', 0)
    resolver = ChinaListDNS.new(nameserver_port: [['127.0.0.1', socket.addr[1]]])
    resolver.timeouts = 1

    [codes::NXDomain, codes::NoError, codes::ServFail].each do |rcode|
        responder = Thread.new do
            packet, peer = socket.recvfrom(512)
            reply = Resolv::DNS::Message.decode(packet)
            reply.qr = 1
            reply.rcode = rcode
            socket.send(reply.encode, 0, peer[3], peer[1])
        end
        result = begin
            resolver.getresources('example.com.', Resolv::DNS::Resource::IN::NS)
        rescue Resolv::DNS::Config::NXDomain
            :nxdomain
        ensure
            responder.kill.join
        end

        expect(result).to be == (rcode == codes::NXDomain ? :nxdomain : [])
    end
ensure
    socket&.close
end

{
    'confirmed NXDOMAIN' => [true, true, false, 'NXDOMAIN found for domain example.com', ['NS', 'A']],
    'unconfirmed NXDOMAIN' => [true, false, nil, 'Failed to get correct name server for domain example.com', ['NS', 'A']],
    'empty NS result' => [false, false, nil, 'Failed to get correct name server for domain example.com', ['NS']],
}.each do |description, (ns_nxdomain, a_nxdomain, expected, message, types)|
    it "should handle #{description}" do
        queries = []
        verifier.define_singleton_method(:get_ns_for_tld) { |_tld| ['192.0.2.1'] }
        verifier.define_singleton_method(:resolve) do |domain, type, with_glue: false, detect_nxdomain: false, **|
            queries << [domain, type, detect_nxdomain]
            if detect_nxdomain && (type == 'NS' ? ns_nxdomain : a_nxdomain)
                raise Resolv::DNS::Config::NXDomain
            end
            with_glue ? [[], []] : []
        end

        reported = []
        result = verifier.check_domain('example.com') { |status, text| reported << [status, text] }

        expect(result).to be == expected
        expect(reported).to be == [[expected, message]]
        expect(queries).to be == types.map { |type| ['example.com.', type, true] }
    end
end
