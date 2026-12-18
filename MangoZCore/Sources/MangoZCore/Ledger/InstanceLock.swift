import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum InstanceLockError: Error, Equatable, CustomStringConvertible {
    case openFailed(path: String, code: Int32)
    case alreadyLocked(path: String)
    case lockFailed(path: String, code: Int32)

    public var description: String {
        switch self {
        case .openFailed(let path, let code): return "打不开锁文件 \(path)（errno \(code)）"
        case .alreadyLocked(let path): return "已有实例在跑（\(path) 被占用）"
        case .lockFailed(let path, let code): return "锁文件失败 \(path)（errno \(code)）"
        }
    }
}

/// 单实例锁：`flock(LOCK_EX | LOCK_NB)`，fd 持有到进程退出（或 `release()`）。
/// 抢不到就抛 `alreadyLocked`，调用方退出、绝不双写（技术方案① §02）。
public final class InstanceLock: @unchecked Sendable {
    public let url: URL
    private var fd: Int32

    public init(url: URL) throws {
        self.url = url
        self.fd = -1
        let path = url.path
        let descriptor = open(path, O_RDWR | O_CREAT, 0o644)
        guard descriptor >= 0 else {
            throw InstanceLockError.openFailed(path: path, code: errno)
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw InstanceLockError.alreadyLocked(path: path)
            }
            throw InstanceLockError.lockFailed(path: path, code: code)
        }
        self.fd = descriptor
    }

    public var isHeld: Bool { fd >= 0 }

    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit {
        release()
    }
}
