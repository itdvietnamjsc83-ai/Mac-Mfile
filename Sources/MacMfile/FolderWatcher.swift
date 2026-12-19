import Foundation
import CoreServices

/// Theo dõi một thư mục: có tệp mới, đổi tên, xóa, tệp đang tải về lớn dần (kể cả do trình duyệt,
/// ứng dụng khác hay dịch vụ đám mây) thì báo lại để danh sách tự làm mới như File Explorer của Windows.
///
/// Dùng FSEvents ở mức từng tệp (bắt cả thay đổi nội dung tệp, thư mục bị xóa rồi tạo lại),
/// chỉ quan tâm các mục nằm ngay trong thư mục đang xem, không đệ quy xuống thư mục con.
/// Ổ mạng (SMB, NFS…) không gửi FSEvents nên được kiểm tra định kỳ thay thế.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private var pollTimer: Timer?
    private var pending = false
    private var lastFire = Date.distantPast
    private(set) var path: String?
    /// Gọi trên luồng chính. Sự kiện dồn dập được gộp lại: tối đa một lần mỗi `minInterval` giây,
    /// và luôn có một lần cuối sau đợt thay đổi (tải tệp lớn vẫn thấy cập nhật trong lúc tải).
    var onChange: (() -> Void)?
    private let minInterval: TimeInterval = 0.8

    func watch(_ newPath: String?) {
        guard newPath != path else { return }
        stop()
        path = newPath
        guard let newPath else { return }
        if Self.isLocalVolume(newPath) {
            startStream(newPath)
        } else {
            let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.onChange?() }
            RunLoop.main.add(t, forMode: .common)
            pollTimer = t
        }
    }

    func stop() {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
        }
        pollTimer?.invalidate()
        pollTimer = nil
        pending = false
        path = nil
    }

    deinit { stop() }

    // MARK: FSEvents

    private func startStream(_ dir: String) {
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            me.received(Array(list.prefix(count)))
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes
                                             | kFSEventStreamCreateFlagFileEvents
                                             | kFSEventStreamCreateFlagWatchRoot
                                             | kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(kCFAllocatorDefault, callback, &ctx, [dir] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    private func received(_ paths: [String]) {
        guard let dir = path else { return }
        let base = Self.normalized(dir)
        // Chỉ các mục ngay trong thư mục (hoặc chính thư mục, vd bị đổi tên/xóa). Bỏ qua thư mục con sâu hơn.
        let relevant = paths.contains { p in
            let n = Self.normalized(p)
            return n == base || Self.normalized((n as NSString).deletingLastPathComponent) == base
        }
        if relevant { schedule() }
    }

    private func schedule() {
        guard !pending else { return }
        pending = true
        let wait = max(0.3, minInterval - Date().timeIntervalSince(lastFire))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.pending else { return }
            self.pending = false
            self.lastFire = Date()
            self.onChange?()
        }
    }

    // MARK: Tiện ích

    /// FSEvents trả đường dẫn thật (/private/var…, chữ đã chuẩn hóa): so sánh sau khi chuẩn hóa cả hai phía.
    private static func normalized(_ p: String) -> String {
        let r = (p as NSString).resolvingSymlinksInPath
        let s = r.count > 1 && r.hasSuffix("/") ? String(r.dropLast()) : r
        return s.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func isLocalVolume(_ p: String) -> Bool {
        let v = try? URL(fileURLWithPath: p).resourceValues(forKeys: [.volumeIsLocalKey])
        return v?.volumeIsLocal ?? true
    }
}
