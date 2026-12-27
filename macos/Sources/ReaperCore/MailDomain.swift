import Foundation
import dnssd

/// Whether a domain still takes email, from public DNS. Nothing is sent to it.
enum MailDomain {
    /// Nil when DNS gives no clear answer.
    static func takesMail(_ domain: String) async -> Bool? {
        await Task.detached { lookUp(domain) }.value
    }

    private final class Answer {
        var found: Bool?
        var refuses = false
    }

    private static func lookUp(_ domain: String) -> Bool? {
        let answer = Answer()
        var query: DNSServiceRef?
        let callback: DNSServiceQueryRecordReply = { _, _, _, error, _, type, _, length, data, _, context in
            let answer = Unmanaged<Answer>.fromOpaque(context!).takeUnretainedValue()
            if error == kDNSServiceErr_NoSuchRecord || error == kDNSServiceErr_NoSuchName {
                if answer.found == nil { answer.found = false }
            } else if error == kDNSServiceErr_NoError, type == kDNSServiceType_MX, let data {
                // A lone "." as the server means it takes no mail (RFC 7505)
                answer.refuses = length == 3 && data.load(fromByteOffset: 2, as: UInt8.self) == 0
                answer.found = !answer.refuses
            }
        }
        let started = DNSServiceQueryRecord(
            &query, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates), 0, domain + ".", UInt16(kDNSServiceType_MX),
            UInt16(kDNSServiceClass_IN), callback, Unmanaged.passUnretained(answer).toOpaque())
        guard started == kDNSServiceErr_NoError, let query else { return nil }
        defer { DNSServiceRefDeallocate(query) }
        let end = Date() + 5
        while answer.found == nil {
            var p = pollfd(fd: DNSServiceRefSockFD(query), events: Int16(POLLIN), revents: 0)
            guard end > Date(), poll(&p, 1, Int32(max(1, end.timeIntervalSinceNow * 1000))) > 0,
                DNSServiceProcessResult(query) == kDNSServiceErr_NoError
            else { return nil }
        }
        if answer.found == true { return true }
        if answer.refuses { return false }
        // With no mail server listed, mail goes to the domain's own address
        var list: UnsafeMutablePointer<addrinfo>?
        let code = getaddrinfo(domain, nil, nil, &list)
        if let list { freeaddrinfo(list) }
        return code == 0 ? true : code == EAI_NONAME ? false : nil
    }
}
