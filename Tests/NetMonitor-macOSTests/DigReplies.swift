// Real /usr/bin/dig output from a throwaway DNS server on 127.0.0.1 (#884): the same query asked both ways.

enum DigReplies {
    static let ipv4 = DigReply(
        type: .a,
        short: #"""
        192.0.2.1
        192.0.2.2

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 45996
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 2, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	A	192.0.2.1
        host.example.test.	60	IN	A	192.0.2.2


        """#
    )
    static let aaaa = DigReply(
        type: .aaaa,
        short: #"""
        2001:db8::1

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 40477
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	AAAA	2001:db8::1


        """#
    )
    static let mx = DigReply(
        type: .mx,
        short: #"""
        10 mail.example.test.
        20 backup.example.test.

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 25656
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 2, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	MX	10 mail.example.test.
        host.example.test.	60	IN	MX	20 backup.example.test.


        """#
    )
    static let txt = DigReply(
        type: .txt,
        short: #"""
        "v=spf1 include:_spf.example.test ~all"
        "two  spaces; and \"quotes\"" "second string"

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 29901
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 2, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	TXT	"v=spf1 include:_spf.example.test ~all"
        host.example.test.	60	IN	TXT	"two  spaces; and \"quotes\"" "second string"


        """#
    )
    static let cnameChain = DigReply(
        type: .a,
        short: #"""
        edge.example.test.
        pop.example.test.
        192.0.2.9

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 41476
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 3, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	CNAME	edge.example.test.
        edge.example.test.	60	IN	CNAME	pop.example.test.
        pop.example.test.	60	IN	A	192.0.2.9


        """#
    )
    static let soa = DigReply(
        type: .soa,
        short: #"""
        ns1.example.test. admin.example.test. 2026122601 7200 3600 1209600 300

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 48606
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	SOA	ns1.example.test. admin.example.test. 2026122601 7200 3600 1209600 300


        """#
    )
    static let ns = DigReply(
        type: .ns,
        short: #"""
        ns1.example.test.
        ns2.example.test.

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 44906
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 2, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	NS	ns1.example.test.
        host.example.test.	60	IN	NS	ns2.example.test.


        """#
    )
    static let ptr = DigReply(
        type: .ptr,
        short: #"""
        router.example.test.

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 54359
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	PTR	router.example.test.


        """#
    )
    static let caa = DigReply(
        type: .caa,
        short: #"""
        0 issue "ca.example.test"

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 51508
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	CAA	0 issue "ca.example.test"


        """#
    )
    static let srv = DigReply(
        type: .srv,
        short: #"""
        10 5 5060 sip.example.test.
        20 0 5061 sip2.example.test.

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 12734
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 2, AUTHORITY: 0, ADDITIONAL: 0

        ;; ANSWER SECTION:
        host.example.test.	60	IN	SRV	10 5 5060 sip.example.test.
        host.example.test.	60	IN	SRV	20 0 5061 sip2.example.test.


        """#
    )
    /// Refused, with `+qr` in `~/.digrc`: the outgoing query's header comes first.
    static let refusedAfterTheQuery = DigReply(
        type: .a,
        short: "",
        full: #"""
        ;; Sending:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 41203
        ;; flags: rd ad; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 1

        ;; OPT PSEUDOSECTION:
        ; EDNS: version: 0, flags:; udp: 4096
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: REFUSED, id: 41203
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0


        """#
    )
    static let servfail = DigReply(
        type: .a,
        short: #"""

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 8267
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0


        """#
    )
    static let refused = DigReply(
        type: .a,
        short: #"""

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: REFUSED, id: 7911
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0


        """#
    )
    static let nxdomain = DigReply(
        type: .a,
        short: #"""

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 19459
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0


        """#
    )
    static let notimp = DigReply(
        type: .a,
        short: #"""

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOTIMP, id: 52237
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0

        ;; WARNING: EDNS query returned status NOTIMP - retry with '+noedns'


        """#
    )
    static let noAnswers = DigReply(
        type: .a,
        short: #"""

        """#,
        full: #"""
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 58444
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0


        """#
    )

    static let withRecords = [ipv4, aaaa, mx, txt, cnameChain, soa, ns, ptr, caa, srv]
}
