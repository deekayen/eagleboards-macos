import EagleBoardsCore
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import CheckInServer

/// What the sign-in tablets can and cannot reach.
@MainActor
@Suite("Check-in server")
struct CheckInServerTests {
    let scratch: ScratchFolder
    let event: BoardEvent

    init() throws {
        scratch = try ScratchFolder()
        event = try BoardEvent(folder: DataFolder(root: scratch.url), date: "2026-09-22")
    }

    struct Reply: Sendable {
        let status: HTTPResponse.Status
        let headers: HTTPFields
        let body: String
        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]) ?? [:]
        }
    }

    private func send(
        _ uri: String, method: HTTPRequest.Method = .get, form: String? = nil, headers extra: HTTPFields = [:]
    ) async throws -> Reply {
        let application = Application(router: CheckInServer.router(for: event))
        return try await application.test(.router) { client in
            var headers: HTTPFields = form == nil ? [:] : [.contentType: "application/x-www-form-urlencoded"]
            for field in extra { headers[field.name] = field.value }
            let response = try await client.execute(
                uri: uri,
                method: method,
                headers: headers,
                body: form.map { ByteBuffer(string: $0) }
            )
            return Reply(status: response.status, headers: response.headers, body: String(buffer: response.body))
        }
    }

    @Test(arguments: [
        ("/", "text/html", "Please sign in"),
        ("/youth_register", "text/html", "Youth sign-in"),
        ("/adult_register", "text/html", "Adult sign-in"),
        ("/checkin.css", "text/css", "WCAG 2.2 AA"),
        ("/checkin.js", "text/javascript", "ebSignInForm"),
    ])
    func theSignInPagesAreServed(path: String, contentType: String, marker: String) async throws {
        let reply = try await send(path)
        #expect(reply.status == .ok)
        #expect(reply.headers[.contentType]?.hasPrefix(contentType) == true)
        #expect(reply.body.contains(marker))
        #expect(reply.headers[.cacheControl] == "no-store")
        #expect(reply.headers[.init("X-Frame-Options")!] == "DENY")
    }

    /// A page on another web site can make a browser post a form to a Mac on
    /// the venue network. The browser names that site in `Origin`, which is
    /// not the address the Mac was reached at (the router test client reaches it
    /// as `localhost`), so the post is refused and no
    /// record is written. A sign-in page's own post, and a post with no
    /// `Origin` at all (curl, the CI smoke test), go through.
    @Test func aPostFromAnotherSiteIsRefusedAndWritesNothing() async throws {
        let form = "First=Casey&Last=Crosssite&UnitType=Troop&Unit=1&BoardType=Final&Email=NONE"
        let refused = try await send(
            "/register-youth", method: .post, form: form,
            headers: [.origin: "https://evil.example"])
        #expect(refused.status == .forbidden)
        #expect(event.scouts.isEmpty)

        let nullOrigin = try await send(
            "/register-youth", method: .post, form: form,
            headers: [.origin: "null"])
        #expect(nullOrigin.status == .forbidden)

        let samePage = try await send(
            "/register-youth", method: .post, form: form,
            headers: [.origin: "http://localhost"])
        #expect(samePage.status == .ok)
        #expect(event.scouts.count == 1)
    }

    @Test func aPostWithNoOriginStillWorks() async throws {
        let form = "First=Casey&Last=Curl&UnitType=Troop&Unit=1&BoardType=Final&Email=NONE"
        let reply = try await send("/register-youth", method: .post, form: form)
        #expect(reply.status == .ok)
    }

    @Test(arguments: [
        ("http://192.168.0.10:8080", "192.168.0.10:8080", true),
        ("http://localhost:8080", "LOCALHOST:8080", true),
        ("http://192.168.0.10", "192.168.0.10", true),
        ("http://192.168.0.10:8080", "192.168.0.10:9090", false),
        ("http://evil.example", "192.168.0.10:8080", false),
        ("null", "192.168.0.10:8080", false),
        ("", "192.168.0.10:8080", false),
    ])
    func anOriginMustNameTheHostAndPortItWasServedFrom(origin: String, host: String, same: Bool) {
        #expect(SameOriginPosts<BasicRequestContext>.isSameOrigin(origin, host: host) == same)
    }

    /// The operator's screens are windows in the Mac app. None of the Java
    /// app's operator pages or record endpoints exist here, so nobody at the
    /// door can read the adult history or move a board. Nothing here reads a
    /// query string either, so there is no filter that could match a youth's
    /// phone number or birthdate and say whose it is (SPEC.md D-7, D-8). Nor
    /// are the Java Event page's change stream, check-in address and QR code
    /// (its event test section 22): the Mac's windows observe the event and
    /// show the address themselves.
    @Test(arguments: [
        "/scheduler", "/admin", "/configure", "/help",
        "/events", "/checkin-address", "/checkin-qr?url=http%3A%2F%2F127.0.0.1%3A8080%2F",
        "/youth-cells?cols=Email,Phone,DOB", "/adult-cells", "/adult-history-cells", "/room-cells",
        "/youth-cells?cols=Last&filter=Phone~555-0101", "/youth-cells?cols=Last&filter=DOB~2011-02-03",
        "/youth-scheduled-cells?cols=Last,Phone", "/youth-scheduled-cells?cols=Last,Phone&fmt=csv&filename=Youth.csv",
        "/adult-autofill", "/adult-autofill?op=list", "/youth-autofill?op=list", "/config-autofill?Name=DEFAULT",
        "/youth-autofill?Email=Lena.Lookup@Example.org&fmt=json",
        "/../Package.swift", "/checkin.js/../../Package.swift", "/index.html",
    ])
    func operatorPagesAndRecordsAreNotReachable(path: String) async throws {
        #expect(try await send(path).status == .notFound)
    }

    @Test(arguments: [
        "/seat-board", "/complete-board", "/reset-board", "/adult-update", "/room-update", "/update-config",
        "/youth-update", "/youth-scheduled-update",
    ])
    func boardActionsAreNotReachable(path: String) async throws {
        #expect(try await send(path, method: .post, form: "ScoutID=x").status == .notFound)
    }

    @Test func aYouthSignsInAndAppearsOnTheListWithoutTheirContactDetails() async throws {
        let reply = try await send(
            "/register-youth", method: .post,
            form:
                "Email=jan%40example.org&ID=&First=Jan&Last=Doe&Phone=770-555-0100&DOB=1%2F2%2F2010&UnitType=Troop&Unit=1776&BoardType=Final&Leader=Lee+Leader"
        )
        #expect(reply.status == .ok)
        #expect(reply.body == "OK.")
        #expect(event.scouts.count == 1)
        #expect(event.scouts.first?.leader == "Lee Leader")
        #expect(event.scouts.first?.dateOfBirth == "", "a birthdate from an older cached page is not kept (D-7)")
        #expect(event.scouts.first?.phone == "", "nor is a phone number (D-8)")

        let lists = try await send("/api/checked-in")
        #expect(lists.status == .ok)
        let youth = try #require(lists.json["youth"] as? [[String: String]])
        #expect(youth.count == 1)
        #expect(Set(youth[0].keys) == ["time", "last", "first", "unitType", "unit"])
        #expect(!lists.body.contains("jan@example.org"))
        #expect(!lists.body.contains("770-555-0100"))
        #expect(lists.json["refreshSeconds"] as? Int == 30)
    }

    @Test func theAdultFormListsYouthByNameAndUnitOnly() async throws {
        _ = try await send(
            "/register-youth", method: .post,
            form:
                "First=Jan&Last=Doe&Email=jan%40example.org&Phone=770-555-0100&UnitType=Troop&Unit=1776&BoardType=Final"
        )
        _ = try await send(
            "/register-youth", method: .post,
            form: "First=Pia&Last=Proposal&Email=pia%40example.org&UnitType=Troop&Unit=1777&BoardType=Project")
        let reply = try await send("/api/scout-choices")
        #expect(reply.status == .ok)
        let youth = try #require(try JSONSerialization.jsonObject(with: Data(reply.body.utf8)) as? [[String: String]])
        #expect(youth.count == 1, "a youth here for a project proposal has no introduction, so is not offered (D-23)")
        #expect(Set(youth[0].keys) == ["id", "first", "last", "unitType", "unit"])
        #expect(youth[0]["id"] == "SCOUT:Doe:Jan:1776")
        #expect(!reply.body.contains("jan@example.org"))
        #expect(!reply.body.contains("770-555-0100"))
        #expect(event.scouts.first?.phone == "", "a phone number from an older cached page is not kept (D-8)")
    }

    @Test func aRefusalComesBackInWords() async throws {
        let reply = try await send("/register-adult", method: .post, form: "First=&Last=")
        #expect(reply.status == .badRequest)
        #expect(reply.body.contains("first and last name"))
        #expect(event.adults.isEmpty)
    }

    @Test func anAdultSignsIn() async throws {
        let reply = try await send(
            "/register-adult", method: .post,
            form:
                "Email=morgan%40example.org&First=Morgan&Last=Member&Phone=555&UnitType=District&Unit=&FinalBoard=Chair&ProjectReview=Member"
        )
        #expect(reply.status == .ok)
        #expect(event.adults.first?.unitName == "District")
        #expect(event.adultHistory.count == 1)
    }

    /// A sign-in page that hears nothing in 15 seconds tells the person to try
    /// again (SPEC.md D-18, amended 2026-12-03), though the first post may have
    /// arrived. Sending it again updates the same record and keeps its number.
    @Test func aSignInSentAgainUpdatesTheSameRecord() async throws {
        let youth = "First=Wren&Last=Walkin&Email=NONE&UnitType=Troop&Unit=1776&BoardType=Final"
        #expect(try await send("/register-youth", method: .post, form: youth).body == "OK.")
        #expect(try await send("/register-youth", method: .post, form: youth).body == "OK.")
        #expect(event.scouts.count == 1, "one youth, not two")
        #expect(event.scouts.first?.regNum == "W1", "and still the first walk-in")
        _ = try await send(
            "/register-youth", method: .post,
            form: "First=Ned&Last=Next&Email=NONE&UnitType=Troop&Unit=1777&BoardType=Final")
        #expect(event.scouts.map(\.regNum) == ["W1", "W2"], "the next walk-in is the second")

        let adult = "Email=avery%40example.org&First=Avery&Last=Again&UnitType=Troop&Unit=2001&FinalBoard=Member"
        #expect(try await send("/register-adult", method: .post, form: adult).body == "OK.")
        #expect(try await send("/register-adult", method: .post, form: adult).body == "OK.")
        #expect(event.adults.count == 1, "one adult, not two")
        #expect(event.adultHistory.count == 1, "and one row in the adult history")
    }

    @Test func lookupsFillTheFormAndNothingMore() async throws {
        try event.mergeSignUps(
            [
                SignUpEntry(
                    startDate: "2026-09-22", firstName: "jan", lastName: "doe", item: "Eagle Board of Review",
                    email: "jan@example.org", customAnswers: ["Troop 1776", "7705550100", "lee leader"])
            ], month: "2026-09")
        try event.registerAdult([
            "First": "Morgan", "Last": "Member", "Email": "morgan@example.org", "UnitType": "Troop", "Unit": "5",
            "Phone": "770-555-0110",
        ])
        let signedIn = try #require(event.adultHistory.first?.boardHistory)
        // A pre-registration from before D-7 and D-8 may still hold both.
        var scheduled = try #require(event.scheduledYouth(matchingEmail: "jan@example.org"))
        scheduled.phone = "770-555-0100"
        scheduled.dateOfBirth = "1/2/2010"
        try event.updateYouth(scheduled, scheduled: true)

        let youth = try await send("/api/youth-lookup", method: .post, form: "email=JAN%40example.org")
        #expect(youth.json["First"] as? String == "Jan")
        #expect(youth.json["Leader"] as? String == "Lee Leader")
        #expect(Set(youth.json.keys) == Set(CheckInServer.youthPrefillColumns))
        #expect(youth.json["Phone"] == nil && youth.json["DOB"] == nil)
        #expect(!youth.body.contains("770-555-0100"), "a youth's phone on file is not pre-filled (D-8)")
        #expect(!youth.body.contains("1/2/2010"), "nor a birthdate (D-7)")

        let adult = try await send("/api/adult-lookup", method: .post, form: "email=morgan%40example.org")
        #expect(adult.json["Last"] as? String == "Member")
        #expect(adult.json["Phone"] as? String == "770-555-0110", "an adult's phone still is")
        #expect(Set(adult.json.keys) == Set(CheckInServer.adultPrefillColumns))
        #expect(!signedIn.isEmpty && !adult.body.contains(signedIn), "board history stays in the app")

        #expect(try await send("/api/adult-lookup", method: .post, form: "email=nobody%40example.org").body == "{}")
        #expect(try await send("/api/adult-lookup", method: .post, form: "email=NONE").body == "{}")
    }

    /// Java event test section 24, the youth phone number (SPEC.md D-8), over
    /// HTTP as the Java script does it. BoardEventTests follows the same
    /// youth through the data files, the report and the exported lists.
    @Test func aYouthsPhoneNumberIsNotKeptButAnAdultsStillFillsTheirForm() async throws {
        let oldPage =
            "Last=Oldpage&First=Olive&Email=op%40example.org&Phone=555-0101&UnitType=Troop&Unit=4402&BoardType=Final&DOB=2011-02-03"
        #expect(try await send("/register-youth", method: .post, form: oldPage).body == "OK.")
        var olive = try #require(event.scout(id: "SCOUT:Oldpage:Olive:4402"))
        #expect(olive.phone == "" && olive.dateOfBirth == "", "neither is kept from an old cached page")

        // One on file from before D-7 and D-8, put there by hand.
        olive.phone = "555-0101"
        olive.dateOfBirth = "2011-02-03"
        try event.updateYouth(olive)
        let again =
            oldPage
            .replacingOccurrences(of: "555-0101", with: "555-0199")
            .replacingOccurrences(of: "2011-02-03", with: "2012-12-12")
        #expect(try await send("/register-youth", method: .post, form: again).body == "OK.")
        #expect(event.scout(id: olive.id)?.phone == "555-0101", "signing in again neither changes nor blanks it")
        #expect(event.scout(id: olive.id)?.dateOfBirth == "2011-02-03")
        let lists = try await send("/api/checked-in").body + send("/api/scout-choices").body
        #expect(
            !lists.contains("555-0101") && !lists.contains("2011-02-03"), "and the lists at the door never carry it")

        _ = try await send(
            "/register-adult", method: .post,
            form:
                "Last=Phoneon&First=Adele&Email=adele%40example.org&Phone=555-0102&UnitType=Troop&Unit=4403&ProjectReview=Member&FinalBoard=Member"
        )
        let adult = try await send("/api/adult-lookup", method: .post, form: "email=adele%40example.org")
        #expect(adult.json["Phone"] as? String == "555-0102", "an adult's phone number still fills in their form")
    }

    @Test func anOversizedBodyIsRefused() async throws {
        let huge = "First=" + String(repeating: "x", count: FormFields.maximumBodyBytes + 1)
        let reply = try await send("/register-youth", method: .post, form: huge)
        #expect(reply.status == .contentTooLarge)
        #expect(event.scouts.isEmpty)
    }

    @Test func theServerListensAndStops() async throws {
        let (portStream, portContinuation) = AsyncStream<Int>.makeStream()
        let event = self.event
        let server = Task {
            try await CheckInServer.run(event: event, host: "127.0.0.1", port: 0) { port in
                portContinuation.yield(port)
            }
        }
        var ports = portStream.makeAsyncIterator()
        let port = try #require(await ports.next())
        #expect(port > 0)

        let (data, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/")!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self).contains("Please sign in"))

        server.cancel()
        _ = await server.result
        await #expect(throws: (any Error).self) {
            _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/")!)
        }
    }

    /// The network chosen in Settings › General pins the server to its
    /// address, and 127.0.0.1 answers beside it on the same port, for this
    /// Mac's own browser and File › Open Sign-In Page in Browser.
    @Test(.enabled(if: !SignInNetwork.current().isEmpty, "needs an IPv4 network besides loopback"))
    func aPinnedNetworkStillAnswersOnThisMac() async throws {
        let pinned = try #require(SignInNetwork.current().first).ipv4
        let (portStream, portContinuation) = AsyncStream<Int>.makeStream()
        let event = self.event
        let server = Task {
            try await CheckInServer.run(event: event, host: pinned, port: 0) { port in
                portContinuation.yield(port)
            }
        }
        var ports = portStream.makeAsyncIterator()
        let port = try #require(await ports.next())
        #expect(port > 0)

        for host in [pinned, "127.0.0.1"] {
            let (data, response) = try await URLSession.shared.data(from: URL(string: "http://\(host):\(port)/")!)
            #expect((response as? HTTPURLResponse)?.statusCode == 200, "on \(host)")
            #expect(String(decoding: data, as: UTF8.self).contains("Please sign in"), "on \(host)")
        }
        // Pinned, it is not on this Mac's other networks. A request to a VPN's
        // own address can hang, not be refused, so take the port there
        // instead: a plain bind fails while anything listens on 0.0.0.0.
        #expect(!Self.canBind(pinned, port), "the check sees an address in use")
        if let other = SignInNetwork.current().first(where: { $0.ipv4 != pinned })?.ipv4 {
            #expect(Self.canBind(other, port), "not on \(other)")
        }

        server.cancel()
        _ = await server.result
        for host in [pinned, "127.0.0.1"] {
            await #expect(throws: (any Error).self, "\(host) stops too") {
                _ = try await URLSession.shared.data(from: URL(string: "http://\(host):\(port)/")!)
            }
        }
    }

    /// Another program on every network at the port, as the Java app is on
    /// 8080, stops a pinned start just as it stops Every Network's. Otherwise
    /// BSD lets the pinned address bind beside it and take its tablets.
    @Test(.enabled(if: !SignInNetwork.current().isEmpty, "needs an IPv4 network besides loopback"))
    func aPinnedNetworkRefusesAPortServedOnEveryNetwork() async throws {
        let pinned = try #require(SignInNetwork.current().first).ipv4
        let (other, port) = try #require(Self.listenOnEveryNetwork())
        #expect(CheckInServer.someoneServesEveryNetwork(port: port))

        for host in [pinned, "127.0.0.1"] {
            let result = await Self.startBriefly(event, host: host, port: port)
            #expect(throws: CheckInServer.PortInUse.self, "on \(host)") { try result.get() }
        }

        close(other)
        #expect(!CheckInServer.someoneServesEveryNetwork(port: port), "free once the other program lets go")
    }

    /// The station's own last run, on Every Network or pinned, leaves
    /// connections in TIME_WAIT at the port. Choosing a network restarts it
    /// on that port, and that must not read as another program.
    @Test(.enabled(if: !SignInNetwork.current().isEmpty, "needs an IPv4 network besides loopback"))
    func aRestartOnTheSamePortIsNotRefused() async throws {
        let pinned = try #require(SignInNetwork.current().first).ipv4
        let event = self.event
        var port = 0
        for host in ["0.0.0.0", pinned, pinned] {
            let (ports, running) = AsyncStream<Int>.makeStream()
            let requested = port
            let server = Task {
                // A start that fails ends the stream, so the wait below ends too.
                defer { running.finish() }
                try await CheckInServer.run(event: event, host: host, port: requested) { running.yield($0) }
            }
            var bound = ports.makeAsyncIterator()
            let served = await bound.next()
            #expect(served != nil, "started on \(host) at port \(port)")
            port = served ?? port
            // The server closes first, so its side of the connection waits.
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
            request.setValue("close", forHTTPHeaderField: "Connection")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200, "on \(host)")
            server.cancel()
            _ = await server.result
        }
    }

    /// Start the server and wait for it to stop, cancelling it after 5
    /// seconds should it start serving.
    private static func startBriefly(_ event: BoardEvent, host: String, port: Int) async -> Result<Void, any Error> {
        let server = Task { try await CheckInServer.run(event: event, host: host, port: port) }
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            server.cancel()
        }
        let result = await server.result
        deadline.cancel()
        return result
    }

    /// A plain listener on 0.0.0.0 at a free port, as another program would
    /// hold it, with SO_REUSEADDR as the JVM sets it.
    private static func listenOnEveryNetwork() -> (socket: Int32, port: Int)? {
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard listening else {
            close(listener)
            return nil
        }
        return (listener, Int(UInt16(bigEndian: address.sin_port)))
    }

    /// Whether a socket without SO_REUSEADDR can bind `host:port`. BSD
    /// refuses it while another socket holds that address or 0.0.0.0 at the
    /// port, and allows it beside a different specific address.
    private static func canBind(_ host: String, _ port: Int) -> Bool {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return false }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return false }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}

@Suite("Form bodies")
struct FormFieldsTests {
    @Test func decodesTheWayBrowsersEncode() {
        let fields = FormFields.parse(
            "Leader=Lee+Leader&Email=jan%40example.org&Notes=a%2Bb&Empty=&Flag&First=1&First=2")
        #expect(fields["Leader"] == "Lee Leader")
        #expect(fields["Email"] == "jan@example.org")
        #expect(fields["Notes"] == "a+b")
        #expect(fields["Empty"] == "")
        #expect(fields["Flag"] == "")
        #expect(fields["First"] == "1", "the first value wins")
    }
}

/// A throwaway data folder, removed when the test is done. Synthetic data only.
final class ScratchFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "eagleboards-server-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}
