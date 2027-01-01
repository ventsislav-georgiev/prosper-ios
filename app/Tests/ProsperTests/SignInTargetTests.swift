import Foundation
import XCTest
@testable import Prosper

// #3581: the target rows of the Mac's WebSignInsTests at f429e7581.
final class SignInTargetTests: XCTestCase {
    private func refusal(for name: String = "work-vault", _ change: (inout SignInTarget.Raw) -> Void) -> SignInTarget.Refusal? {
        var raw = PasskeySample.raw()
        change(&raw)
        do throws(SignInTarget.Refusal) { _ = try SignInTarget(raw, for: name); return nil } catch { return error }
    }

    func testTheNameOfATarget() {
        XCTAssertNil(refusal { _ in })
        XCTAssertEqual(refusal(for: "shop") { _ in }, .name, "not the one that was asked for")
        for (name, isGood) in [("a", true), (String(repeating: "a", count: 64), true), ("A.b_c-9", true), ("", false), (String(repeating: "a", count: 65), false),
                               ("a b", false), ("https://a", false), ("a/b", false), ("\u{e9}", false), ("a\n", false)] {
            XCTAssertEqual(refusal(for: name) { $0.name = name }, isGood ? nil : .name, name)
        }
    }

    func testTheHostsOfATarget() throws {
        for host in ["a.xn--bcher-kva.example", "xn--bcher-kva.example"] { XCTAssertNil(refusal { $0.sites.append(host) }, host) }
        for host in ["", "example", "*", "*.example.test", "Shop.example", "shop.example.", "192.0.2.1", "[2001:db8::1]", "shop.example:443", "https://shop.example",
                     "b\u{fc}cher.example", "localhost", "shop.example/", String(repeating: "a.", count: 126) + "example"] {
            XCTAssertEqual(refusal { $0.sites.append(host) }, .host, host)
            XCTAssertEqual(refusal { $0.signin.append(host) }, .host, host)
            XCTAssertEqual(refusal { $0.parts.append(host) }, .host, host)
        }
        XCTAssertEqual(refusal { $0.sites = [] }, .noSites)
        XCTAssertNil(refusal { $0.signin = [] }, "a site can ask itself")
        XCTAssertNil(refusal { $0.parts = (1...37).map { "p\($0).example" } })
        XCTAssertEqual(refusal { $0.parts = (1...38).map { "p\($0).example" } }, .tooManyHosts, "41 in all")
        XCTAssertEqual(try SignInTarget(PasskeySample.raw(), for: "work-vault").asking, ["shop.example", "login.shop.example", "other.test"], "no part may ask")
    }

    func testTheStartOfATarget() {
        let long = "https://shop.example/"
        XCTAssertNil(refusal { $0.start = long + String(repeating: "a", count: 2048 - long.utf8.count) })
        XCTAssertEqual(refusal { $0.start = long + String(repeating: "a", count: 2049 - long.utf8.count) }, .start)
        for start in ["https://shop.example:443/", "HTTPS://SHOP.example/"] { XCTAssertNil(refusal { $0.start = start }, start) }
        for start in ["", "shop.example", "http://shop.example/", "https://shop.example:8443/", "https://me@shop.example/", "https://:x@shop.example/", "https://192.0.2.1/",
                      "javascript:alert(1)", "https://shop.example/ a", "https://shop.example/\n", "https://shop.example/\u{e9}"] {
            XCTAssertEqual(refusal { $0.start = start }, .start, start)
        }
        for start in ["https://evilshop.example/", "https://shop.example.evil.test/", "https://a.shop.example/", "https://shop.example./"] {
            XCTAssertNotNil(refusal { $0.start = start }, start)
        }
        XCTAssertEqual(refusal { $0.start = "https://other.test/" }, .startHost, "a sign-in host is no site")
    }

    func testWhatIsNeverATarget() throws {
        var seen: Set<SignInNever.Reason> = []
        XCTAssertEqual(SignInNever.hosts.count, 65, "as many as the Mac has")
        for (host, reason) in SignInNever.hosts {
            seen.insert(reason)
            XCTAssertEqual(PasskeyAsk.name(host), host, "written as it is compared")
            for name in [host, "a.b." + host] { XCTAssertEqual(refusal { $0.sites.append(name) }, .never, name) }
            for name in ["not" + host, host + ".example"] where !name.hasPrefix("accounts.google.") { XCTAssertNil(refusal { $0.sites.append(name) }, name) }
            XCTAssertNil(refusal { $0.signin.append(host) }, "a sign-in host is no site: \(host)")
        }
        XCTAssertEqual(seen, Set(SignInNever.Reason.allCases))
        for end in ["test", "co.test"] { XCTAssertEqual(refusal { $0.sites.append("accounts.google." + end) }, .never, "one for each country") }
    }

    func testAConsole() throws {
        XCTAssertFalse(try SignInTarget(PasskeySample.raw(), for: "work-vault").isConsole)
        for host in SignInNever.consoles + SignInNever.phoneConsoles {
            for name in [host, "a." + host] {
                var raw = PasskeySample.raw()
                raw.sites.append(name)
                XCTAssertTrue(try SignInTarget(raw, for: "work-vault").isConsole, name)
            }
            XCTAssertFalse(SignInNever.isConsole("not" + host), host)
        }
    }

    func testATargetIsKeptAsItWasWritten() throws {
        let raw = PasskeySample.raw()
        XCTAssertTrue(raw.strict)
        XCTAssertEqual(try JSONDecoder().decode(SignInTarget.Raw.self, from: JSONEncoder().encode(raw)), raw)
        XCTAssertEqual(try SignInTarget(raw, for: raw.name).raw, raw)
    }
}
