import Darwin
import XCTest
@testable import MediaStackKit

/// Проверка должна видеть каждый слушатель, который компонент мог оставить:
/// приложения Servarr привязываются к wildcard IPv6, Transmission и Bazarr —
/// к IPv4, а проверка одного адреса сообщает остальные как свободные — из-за
/// чего новый запуск вступал в гонку за старый сокет и умирал с
/// «address already in use».
final class PortCheckerTests: XCTestCase {
    func testFreePortIsFree() {
        let port = TestSupport.freePort()
        XCTAssertTrue(PortChecker.isFree(port: port))
    }

    func testIPv4LoopbackListenerMakesPortBusy() throws {
        let port = TestSupport.freePort()
        let listener = try TestSupport.occupy(port: port, family: AF_INET, host: "127.0.0.1")
        defer { close(listener) }
        XCTAssertFalse(PortChecker.isFree(port: port))
    }

    func testIPv4WildcardListenerMakesPortBusy() throws {
        let port = TestSupport.freePort()
        let listener = try TestSupport.occupy(port: port, family: AF_INET, host: "0.0.0.0")
        defer { close(listener) }
        XCTAssertFalse(PortChecker.isFree(port: port))
    }

    func testIPv6WildcardListenerMakesPortBusy() throws {
        let port = TestSupport.freePort()
        let listener = try TestSupport.occupy(port: port, family: AF_INET6)
        defer { close(listener) }
        XCTAssertFalse(
            PortChecker.isFree(port: port),
            "an IPv4-only probe reports a dual-mode [::] listener as free"
        )
    }

    func testInvalidPortsAreNotFree() {
        XCTAssertFalse(PortChecker.isFree(port: 0))
        XCTAssertFalse(PortChecker.isFree(port: -1))
        XCTAssertFalse(PortChecker.isFree(port: 65536))
    }
}
