import Foundation
import ObligationCore
import Testing

/// The lifetimes from analyzerkit's catalog of primitives (ADR-0034): matched on the types the source states, owned by
/// the function that ends them, and the shapes reduced from large projects that must stay silent.
@Suite struct CatalogLifetimeTests {
    private func leaks(_ source: String) -> [Finding] {
        analyze(source, rules: [.leakOnExit], configuration: .default)
    }

    // MARK: - Found

    @Test func `an NSLock member left locked when a call throws`() throws {
        let found = leaks(
            """
            final class Store {
                private let lock = NSLock()
                private var data: [Int] = []
                func append(_ make: () throws -> Int) rethrows {
                    lock.lock()
                    data.append(try make())
                    lock.unlock()
                }
            }
            """
        )
        let only = try #require(found.first)
        #expect(found.count == 1 && only.line == 5 && only.message.contains("NSLock held"))
    }

    @Test func `a local semaphore waited on and signalled only on success`() throws {
        let found = leaks(
            """
            func run(_ work: () throws -> Void) rethrows {
                let semaphore = DispatchSemaphore(value: 1)
                semaphore.wait()
                try work()
                semaphore.signal()
            }
            """
        )
        #expect(try #require(found.first).message.contains("semaphore balance"))
    }

    @Test func `security-scoped access discarded with an underscore and not stopped on a throw`() {
        let found = leaks(
            """
            func read(_ url: URL) throws -> Data {
                _ = url.startAccessingSecurityScopedResource()
                let data = try Data(contentsOf: url)
                url.stopAccessingSecurityScopedResource()
                return data
            }
            """
        )
        #expect(found.map(\.line) == [2])
    }

    @Test func `an unfair lock taken on its address and left on a return`() {
        let found = leaks(
            """
            final class Counter {
                private var unfair = os_unfair_lock()
                private var count = 0
                func bump(_ limit: Int) {
                    os_unfair_lock_lock(&unfair)
                    if count > limit { return }
                    count += 1
                    os_unfair_lock_unlock(&unfair)
                }
            }
            """
        )
        #expect(found.map(\.line) == [5])
    }

    @Test func `a generic allocation on a static member, deallocated only on success`() {
        let found = leaks(
            """
            func fill(_ count: Int, _ body: () throws -> Void) rethrows {
                let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: count)
                try body()
                buffer.deallocate()
            }
            """
        )
        #expect(found.map(\.line) == [2])
    }

    // MARK: - Not found

    @Test func `a lock helper that only acquires, and a lock released in a defer`() {
        #expect(
            leaks(
                """
                final class Store {
                    private let lock = NSLock()
                    private var unfair = os_unfair_lock()
                    private var items: [Int] = []
                    func acquire() { lock.lock() }
                    func release() { lock.unlock() }
                    func deferred(_ make: () throws -> Int) rethrows {
                        lock.lock(); defer { lock.unlock() }
                        items.append(try make())
                    }
                    func helper() { os_unfair_lock_lock(&unfair) }
                }
                """
            ).isEmpty
        )
    }

    @Test func `a semaphore signalled by a closure or before the wait, and one that is a member`() {
        #expect(
            leaks(
                """
                final class Waiter {
                    private let member = DispatchSemaphore(value: 1)
                    func onMember(_ work: () throws -> Void) rethrows {
                        member.wait(); try work(); member.signal()
                    }
                }
                func byClosure(_ queue: DispatchQueue) throws {
                    let s = DispatchSemaphore(value: 0)
                    queue.async { s.signal() }
                    s.wait()
                    try check()
                }
                func signalFirst() throws {
                    let s = DispatchSemaphore(value: 0)
                    s.signal()
                    s.wait()
                    try check()
                }
                func group(_ queue: DispatchQueue) throws {
                    let g = DispatchGroup()
                    g.enter()
                    queue.async { g.leave() }
                    g.wait()
                    try check()
                }
                """
            ).isEmpty
        )
    }

    @Test func `a receiver of no stated type, or of another type, proves nothing`() {
        #expect(
            leaks(
                """
                func untyped(_ thing: AnyObject) throws {
                    thing.lock()
                    try check()
                    thing.unlock()
                }
                func other(_ door: Door) throws {
                    door.lock()
                    try check()
                    door.unlock()
                }
                """
            ).isEmpty
        )
    }

    @Test func `a FileHandle closes itself, and a checked start access is left alone`() {
        #expect(
            leaks(
                """
                func read(_ path: String) throws -> Data {
                    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                    let data = try handle.readToEnd() ?? Data()
                    try handle.close()
                    return data
                }
                func checked(_ url: URL) throws -> Data {
                    guard url.startAccessingSecurityScopedResource() else { return Data() }
                    defer { url.stopAccessingSecurityScopedResource() }
                    return try Data(contentsOf: url)
                }
                """
            ).isEmpty
        )
    }

    @Test func `an acquisition whose result is not the bound value: an argument, a closure's local`() {
        // swift-nio's SocketChannelTest.
        #expect(
            leaks(
                """
                func serve(_ sock: Socket) throws {
                    let future = try sock.withUnsafeHandle { bootstrap.withBoundSocket(dup($0)) }
                    try check()
                    _ = future
                }
                func wake(_ application: UIApplication) throws {
                    // Telegram's AppDelegate: the task begins in a closure the manager keeps, not in the value bound.
                    let manager = Manager(begin: { name in
                        let id = application.beginBackgroundTask(withName: name, expirationHandler: nil)
                        return id
                    })
                    try check()
                    _ = manager
                }
                """
            ).isEmpty
        )
    }

    @Test func `an optional bound by if let holds nothing where the binding fails`() {
        // swift-foundation's createProtectedTemporaryFile.
        #expect(
            leaks(
                """
                func make(_ p: String) throws -> Int32 {
                    for _ in 0..<3 {
                        let result: Int32? = try p.withCString { c in
                            let fd = open(c, O_RDONLY)
                            if fd >= 0 { return fd }
                            return nil
                        }
                        if let result {
                            return result
                        }
                    }
                    throw E()
                }
                """
            ).isEmpty
        )
    }

    @Test func `a failed descriptor in a conjunction, and a mapping compared with MAP_FAILED`() {
        #expect(
            leaks(
                """
                func monitor(_ path: String, _ watch: Bool) throws {
                    let fd = watch ? open(path, O_RDONLY) : -1
                    if watch && fd < 0 { throw E() }
                    defer { if fd >= 0 { close(fd) } }
                    try check()
                }
                func map(_ fd: Int32, _ size: Int) throws -> UnsafeMutableRawPointer {
                    let bytes = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
                    guard bytes != MAP_FAILED else { throw E() }
                    return bytes!
                }
                """
            ).isEmpty
        )
    }

    @Test func `an allocation handed on through its base address, and a member assigned in another #if clause`() {
        #expect(
            leaks(
                """
                func data(_ count: Int) -> Data {
                    let buf = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: count)
                    return Data(bytesNoCopy: buf.baseAddress!, count: count, deallocator: .custom({ p, _ in p.deallocate() }))
                }
                final class Local {
                    var key: UnsafeMutablePointer<Int>
                    init() {
                        #if os(Linux)
                        var key = make()
                        self.key = key
                        #else
                        key = UnsafeMutablePointer<Int>.allocate(capacity: 1)
                        #endif
                    }
                }
                """
            ).isEmpty
        )
    }

    @Test func `a local dispatch group entered and left only on the success path`() {
        let leaky = leaks(
            """
            func run(_ work: () throws -> Void) rethrows {
                let group = DispatchGroup()
                group.enter()
                try work()
                group.leave()
            }
            """
        )
        #expect(leaky.map(\.line) == [3])
        let balanced = leaks(
            """
            func run(_ work: () throws -> Void) rethrows {
                let group = DispatchGroup()
                group.enter()
                defer { group.leave() }
                try work()
            }
            """
        )
        #expect(balanced.isEmpty)
    }

    @Test func `a retained unmanaged handle released only on the success path`() {
        let leaky = leaks(
            """
            func run(_ box: AnyObject, _ work: () throws -> Void) rethrows {
                let handle = Unmanaged.passRetained(box)
                try work()
                handle.release()
            }
            """
        )
        #expect(leaky.map(\.line) == [2])
        let balanced = leaks(
            """
            func run(_ box: AnyObject, _ work: () throws -> Void) rethrows {
                let handle = Unmanaged.passRetained(box)
                defer { handle.release() }
                try work()
            }
            """
        )
        #expect(balanced.isEmpty)
    }

    @Test func `a background task begun and ended only on the success path`() {
        let leaky = leaks(
            """
            func run(_ application: UIApplication, _ work: () throws -> Void) rethrows {
                let task = application.beginBackgroundTask(withName: "sync", expirationHandler: nil)
                try work()
                application.endBackgroundTask(task)
            }
            """
        )
        #expect(leaky.map(\.line) == [2])
        let balanced = leaks(
            """
            func run(_ application: UIApplication, _ work: () throws -> Void) rethrows {
                let task = application.beginBackgroundTask(withName: "sync", expirationHandler: nil)
                defer { application.endBackgroundTask(task) }
                try work()
            }
            """
        )
        #expect(balanced.isEmpty)
    }
}
