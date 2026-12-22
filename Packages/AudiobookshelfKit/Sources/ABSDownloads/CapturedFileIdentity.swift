import Darwin

/// Observed clone facts, not a persistent revision or an adversarial inode-reuse guarantee.
/// Minted from stats relative to producer-owned descriptors, privately validated before commit.
/// Bounded by maximumTracks in the namespace.
struct CapturedFileIdentity: Sendable, Equatable {
    let name: String
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let owner: uid_t
    let links: nlink_t
    let size: off_t

    init(name: String, info: stat) {
        self.name = name
        device = info.st_dev
        inode = info.st_ino
        mode = info.st_mode
        owner = info.st_uid
        links = info.st_nlink
        size = info.st_size
    }

    func matches(_ info: stat) -> Bool {
        matchesOwnedInode(info) && size == info.st_size
    }

    /// Only an unsealed leaf owned by the creating writer (or its failed-write cleanup).
    /// Published/sealed facts must always use the size-sensitive matcher above.
    func matchesOwnedInode(_ info: stat) -> Bool {
        device == info.st_dev && inode == info.st_ino && mode == info.st_mode
            && owner == info.st_uid && links == info.st_nlink
    }
}
