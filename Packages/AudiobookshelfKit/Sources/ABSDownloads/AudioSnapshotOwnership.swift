import Darwin
import Foundation

/// Durable lock metadata only. No cache argument or audio bytes.
/// Descriptors and retained capabilities are released outside consumer/namespace mutexes.
/// Living validation never repairs; storage, not this primitive, must latch terminal loss.
final class AudioSnapshotOwnership: Sendable {
    private enum Leaf: String {
        case fixture = "ownership"
        case production = "AudioSourceSetOwnership-v2"
    }
    private enum Parent: Sendable {
        case origin(AudioSourceRoot)
        case fixture(AudioSourceRoot)
        case structural(AudioSourceRootAncestry)

        func borrow<T>(_ body: (Int32) throws -> T) throws -> T {
            switch self {
            case .origin(let root):
                return try root.withSnapshotOriginDescriptor(body)
            case .fixture(let root):
                try root.validateTestChild()
                return try root.withSnapshotSupportDescriptor(body)
            case .structural(let ancestry):
                return try ancestry.withSupportDescriptor(body)
            }
        }
    }

    private let parent: Parent
    private let leaf: Leaf
    private let anchorFD: Int32
    private let ownerFD: Int32

    private init(parent: Parent, leaf: Leaf, anchorFD: Int32, ownerFD: Int32) {
        self.parent = parent
        self.leaf = leaf
        self.anchorFD = anchorFD
        self.ownerFD = ownerFD
    }

    deinit {
        // Close only: never unlink, rename, repair or unlock another open description.
        close(ownerFD)
        close(anchorFD)
    }

    static func production(root: AudioSourceRoot) throws -> AudioSnapshotOwnership {
        try acquire(parent: .origin(root), leaf: .production)
    }

    static func testFixture(root: AudioSourceRoot) throws -> AudioSnapshotOwnership {
        try acquire(parent: .fixture(root), leaf: .fixture)
    }

    /// Structural tests cannot mint source/cache authority; storage accepts no caller-supplied owner.
    static func structuralFixture(ancestry: AudioSourceRootAncestry) throws -> AudioSnapshotOwnership {
        try acquire(parent: .structural(ancestry), leaf: .fixture)
    }

    private static func acquire(parent: Parent, leaf: Leaf) throws -> AudioSnapshotOwnership {
        try parent.borrow { parentFD in
            if mkdirat(parentFD, leaf.rawValue, 0o700) != 0, errno != EEXIST {
                throw AudioSnapshotError.system("mkdir ownership", errno)
            }
            let anchor = openat(parentFD, leaf.rawValue, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard anchor >= 0 else { throw AudioSnapshotError.system("open ownership", errno) }
            var transferred = false
            defer { if !transferred { close(anchor) } }
            try checkAnchor(parentFD: parentFD, anchorFD: anchor, leaf: leaf)
            let owner = openat(
                anchor, ".owner", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
            guard owner >= 0 else { throw AudioSnapshotError.system("open durable owner", errno) }
            defer { if !transferred { close(owner) } }
            try checkOwner(anchorFD: anchor, ownerFD: owner)
            guard flock(owner, LOCK_EX | LOCK_NB) == 0 else {
                let failure = errno
                if failure == EWOULDBLOCK || failure == EAGAIN { throw AudioSnapshotError.busy }
                throw AudioSnapshotError.system("flock durable owner", failure)
            }
            // Revalidate every name/pin after locking, not just the pre-lock descriptor.
            try parent.borrow { currentParent in
                try checkAnchor(parentFD: currentParent, anchorFD: anchor, leaf: leaf)
                try checkOwner(anchorFD: anchor, ownerFD: owner)
            }
            let result = AudioSnapshotOwnership(parent: parent, leaf: leaf, anchorFD: anchor, ownerFD: owner)
            transferred = true
            return result
        }
    }

    func validate() throws {
        try parent.borrow { parentFD in
            try Self.checkAnchor(parentFD: parentFD, anchorFD: anchorFD, leaf: leaf)
            try Self.checkOwner(anchorFD: anchorFD, ownerFD: ownerFD)
        }
    }

    /// The scope must belong to this exact retained parent, not just the same volume.
    func validate(in scope: AudioSnapshotValidationScope) throws {
        let check: (Int32) throws -> Void = { parentFD in
            try Self.checkAnchor(parentFD: parentFD, anchorFD: self.anchorFD, leaf: self.leaf)
            try Self.checkOwner(anchorFD: self.anchorFD, ownerFD: self.ownerFD)
        }
        switch parent {
        case .origin(let root), .fixture(let root): try scope.withSupportDescriptor(root: root, check)
        case .structural(let ancestry): try scope.withSupportDescriptor(ancestry: ancestry, check)
        }
    }

    private static func checkAnchor(parentFD: Int32, anchorFD: Int32, leaf: Leaf) throws {
        let parent = try AudioSnapshotNamespace.checkDirectory(parentFD)
        let anchor = try AudioSnapshotNamespace.checkDirectory(anchorFD, privateAccess: true)
        guard anchor.st_mode & 0o7777 == 0o700, anchor.st_dev == parent.st_dev else {
            throw AudioSnapshotError.unsafeNamespace
        }
        try checkNamed(parentFD: parentFD, name: leaf.rawValue, pinned: anchor)
        // Bounded scan: even .DS_Store refuses. Never remove unknown contents.
        let scan = openat(anchorFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard scan >= 0 else { throw AudioSnapshotError.system("open ownership listing", errno) }
        guard let stream = fdopendir(scan) else {
            let failure = errno
            close(scan)
            throw AudioSnapshotError.system("open ownership stream", failure)
        }
        defer { closedir(stream) }
        var entries = 0
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw AudioSnapshotError.system("read ownership listing", errno) }
                return
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            entries += 1
            guard entries <= 3, name == "." || name == ".." || name == ".owner" else {
                throw AudioSnapshotError.unsafeNamespace
            }
        }
    }

    private static func checkOwner(anchorFD: Int32, ownerFD: Int32) throws {
        let owner = try AudioSnapshotNamespace.checkFile(ownerFD)
        let anchor = try AudioSnapshotNamespace.checkDirectory(anchorFD, privateAccess: true)
        guard owner.st_mode & 0o7777 == 0o600, owner.st_size == 0, owner.st_dev == anchor.st_dev else {
            throw AudioSnapshotError.unsafeNamespace
        }
        try checkNamed(parentFD: anchorFD, name: ".owner", pinned: owner)
    }

    private static func checkNamed(parentFD: Int32, name: String, pinned: stat) throws {
        var named = stat()
        if fstatat(parentFD, name, &named, AT_SYMLINK_NOFOLLOW) != 0 {
            let failure = errno
            if failure == ENOENT { throw AudioSnapshotError.unsafeNamespace }
            throw AudioSnapshotError.system("stat durable ownership name", failure)
        }
        guard named.st_dev == pinned.st_dev, named.st_ino == pinned.st_ino,
            named.st_mode & S_IFMT == pinned.st_mode & S_IFMT
        else { throw AudioSnapshotError.unsafeNamespace }
    }
}
