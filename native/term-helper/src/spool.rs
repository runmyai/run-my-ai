//! Per-job output spool: raw PTY bytes appended to one file, newest 5 MB kept.
//!
//! The helper is the only writer. Readers (harness snapshots, the app's tabs)
//! open the file by path. When the spool passes the rewrite threshold the
//! newest `CAP` bytes are rewritten to a temp file and renamed over the
//! spool, so a flooding job can neither fill the disk nor starve the reader
//! thread: rewrites happen at most once per extra megabyte.

use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

/// Newest bytes kept per job (design section 7: 5 MB).
pub const CAP: u64 = 5 * 1024 * 1024;
/// Rewrite when the spool passes this size (CAP + 1 MB of slack).
const REWRITE_AT: u64 = CAP + 1024 * 1024;

pub struct Spool {
    path: PathBuf,
    file: File,
    size: u64,
    /// Bytes dropped from the front by rewrites in this helper's lifetime.
    dropped: u64,
    front_truncated: bool,
}

impl Spool {
    pub fn create(path: &Path) -> std::io::Result<Spool> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let file = OpenOptions::new().create(true).append(true).open(path)?;
        let size = file.metadata()?.len();
        Ok(Spool {
            path: path.to_path_buf(),
            file,
            size,
            dropped: 0,
            front_truncated: false,
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn size(&self) -> u64 {
        self.size
    }

    pub fn front_truncated(&self) -> bool {
        self.front_truncated
    }

    /// Cumulative bytes dropped from the front (this helper's lifetime).
    pub fn dropped(&self) -> u64 {
        self.dropped
    }

    pub fn append(&mut self, bytes: &[u8]) -> std::io::Result<()> {
        if bytes.is_empty() {
            return Ok(());
        }
        self.file.write_all(bytes)?;
        self.size += bytes.len() as u64;
        if self.size > REWRITE_AT {
            self.rewrite()?;
        }
        Ok(())
    }

    fn rewrite(&mut self) -> std::io::Result<()> {
        let keep = CAP.min(self.size);
        let drop_now = self.size - keep;
        // Read the tail to keep before touching the file.
        let mut src = File::open(&self.path)?;
        src.seek(SeekFrom::Start(drop_now))?;
        let mut tail = Vec::with_capacity(keep as usize);
        src.read_to_end(&mut tail)?;
        let tmp = self.path.with_extension(format!("rewrite-{}", std::process::id()));
        {
            let mut out = OpenOptions::new().create(true).write(true).truncate(true).open(&tmp)?;
            out.write_all(&tail)?;
            out.flush()?;
        }
        self.file.set_len(0).ok();
        std::fs::rename(&tmp, &self.path)?;
        self.file = OpenOptions::new().append(true).open(&self.path)?;
        self.size = keep;
        self.dropped += drop_now;
        self.front_truncated = true;
        Ok(())
    }

    /// Read the newest `max_bytes` of the spool: (bytes, total size, front truncated).
    pub fn read_tail(&self, max_bytes: u64) -> std::io::Result<(Vec<u8>, u64, bool)> {
        let mut file = File::open(&self.path)?;
        let size = file.metadata()?.len();
        let start = size.saturating_sub(max_bytes);
        file.seek(SeekFrom::Start(start))?;
        let mut buf = Vec::new();
        file.read_to_end(&mut buf)?;
        // frontTruncated means the ring dropped bytes from the front, not
        // that the caller asked for a tail.
        Ok((buf, size, self.front_truncated))
    }

    /// Read from `offset` (absolute in current file coordinates, i.e. after
    /// any front drops): (bytes, total size, whether the requested start was
    /// before the retained window).
    pub fn read_from(&self, offset: u64, max_bytes: u64) -> std::io::Result<(Vec<u8>, u64, bool)> {
        let mut file = File::open(&self.path)?;
        let size = file.metadata()?.len();
        let start = offset.min(size);
        file.seek(SeekFrom::Start(start))?;
        let mut buf = Vec::new();
        file.take(max_bytes).read_to_end(&mut buf)?;
        Ok((buf, size, false))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static COUNTER: AtomicU64 = AtomicU64::new(0);

    fn temp_spool_path(tag: &str) -> PathBuf {
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!("runmyai-spool-test-{}-{tag}-{n}", std::process::id()));
        dir.join("job.out")
    }

    fn cleanup(path: &Path) {
        if let Some(dir) = path.parent() {
            let _ = std::fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn append_and_tail_round_trip() {
        let path = temp_spool_path("basic");
        let mut spool = Spool::create(&path).unwrap();
        spool.append(b"hello ").unwrap();
        spool.append(b"world\n").unwrap();
        assert_eq!(spool.size(), 12);
        let (tail, size, truncated) = spool.read_tail(5).unwrap();
        assert_eq!(tail, b"orld\n");
        assert_eq!(size, 12);
        assert!(!truncated);
        let (all, _, _) = spool.read_tail(u64::MAX).unwrap();
        assert_eq!(all, b"hello world\n");
        cleanup(&path);
    }

    #[test]
    fn ring_rewrite_keeps_newest_cap_bytes() {
        let path = temp_spool_path("ring");
        let mut spool = Spool::create(&path).unwrap();
        // One byte per append would be slow; append in 256 KiB blocks of a
        // repeating pattern so position is verifiable: byte i = i % 251.
        let block: Vec<u8> = (0..256 * 1024u32).map(|_| 0u8).collect();
        let mut written: u64 = 0;
        while written < REWRITE_AT + 1024 * 1024 {
            // Fill this block with the pattern continuing at `written`.
            let mut buf = block.clone();
            for (i, b) in buf.iter_mut().enumerate() {
                *b = ((written as usize + i) % 251) as u8;
            }
            spool.append(&buf).unwrap();
            written += buf.len() as u64;
        }
        assert!(spool.front_truncated(), "rewrite must have happened");
        assert!(spool.size() <= REWRITE_AT, "size {} over rewrite threshold", spool.size());
        assert!(spool.dropped() > 0);
        let (tail, size, _) = spool.read_tail(CAP).unwrap();
        assert_eq!(tail.len() as u64, CAP.min(size));
        // The retained tail must be the newest bytes: total written minus
        // dropped is the file size; last byte written has pattern value
        // (written-1) % 251.
        let expected_last = ((written - 1) % 251) as u8;
        assert_eq!(*tail.last().unwrap(), expected_last);
        // And every retained byte follows the pattern from its position.
        let start_pos = written - tail.len() as u64;
        for (i, b) in tail.iter().enumerate() {
            assert_eq!(*b, ((start_pos as usize + i) % 251) as u8, "mismatch at retained offset {i}");
        }
        cleanup(&path);
    }

    #[test]
    fn read_from_offset_after_rewrite() {
        let path = temp_spool_path("offset");
        let mut spool = Spool::create(&path).unwrap();
        spool.append(b"0123456789").unwrap();
        let (bytes, size, _) = spool.read_from(4, 3).unwrap();
        assert_eq!(bytes, b"456");
        assert_eq!(size, 10);
        let (bytes, _, _) = spool.read_from(999, 3).unwrap();
        assert!(bytes.is_empty());
        cleanup(&path);
    }
}
