import Darwin
import Foundation

/// What the environment a process started with says about CLAUDE_CONFIG_DIR.
public enum ConfigDirLookup: Sendable, Equatable {
    case set(String)
    case unset
    /// The environment could not be read, or was empty.
    case unreadable
}

/// Reads facts about other processes of the same user through sysctl.
public enum ProcessEnv {
    /// CLAUDE_CONFIG_DIR from the environment the process started with (KERN_PROCARGS2). A change the
    /// process made later is not visible. No other variable leaves this function.
    public static func configDir(pid: Int32) -> ConfigDirLookup {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard pid > 0, sysctl(&mib, 2, &argmax, &size, nil, 0) == 0, argmax > 0 else { return .unreadable }
        var buffer = [UInt8](repeating: 0, count: Int(argmax))
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return .unreadable }
        return parseProcArgs(buffer[..<size])
    }

    /// KERN_PROCARGS2 layout: argc (Int32), the executable path, NUL padding, argc argument strings,
    /// then environment strings up to an empty one. Every string ends with NUL.
    static func parseProcArgs(_ bytes: ArraySlice<UInt8>) -> ConfigDirLookup {
        let b = Array(bytes)
        guard b.count >= 4 else { return .unreadable }
        let argc = b[0..<4].withUnsafeBytes { Int(Int32(littleEndian: $0.loadUnaligned(as: Int32.self))) }
        guard argc >= 0 else { return .unreadable }
        var i = 4
        func next() -> ArraySlice<UInt8>? {
            guard i < b.count else { return nil }
            let start = i
            while i < b.count, b[i] != 0 { i += 1 }
            defer { i += 1 }
            return b[start..<i]
        }
        _ = next()
        while i < b.count, b[i] == 0 { i += 1 }
        for _ in 0..<argc { guard next() != nil else { return .unreadable } }
        let key = Array("CLAUDE_CONFIG_DIR=".utf8)
        var any = false
        while let string = next(), !string.isEmpty {
            any = true
            if string.starts(with: key) { return .set(String(decoding: string.dropFirst(key.count), as: UTF8.self)) }
        }
        return any ? .unset : .unreadable
    }

    /// When the process started. Nil when it is gone.
    public static func startTime(pid: Int32) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard pid > 0, sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1e6)
    }
}
