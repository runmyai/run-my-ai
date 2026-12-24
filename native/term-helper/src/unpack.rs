//! `term-helper unpack-7z <archive> <folder>`: unpacks a .7z, or a program with one inside (Git's official archive for
//! Windows), without starting it: that one shows a window of its own.

use std::fs::File;
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom};
use std::path::{Component, Path};

use sevenz_rust2::{ArchiveReader, Password};

/// How a .7z starts: its six bytes and the format's major version.
const START: [u8; 7] = [b'7', b'z', 0xBC, 0xAF, 0x27, 0x1C, 0];
/// The program before the archive is small; the search ends here.
const SEARCHED: u64 = 4 * 1024 * 1024;

/// A file seen from [start] on.
struct From<R> {
    inner: R,
    start: u64,
}

impl<R: Read> Read for From<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.inner.read(buf)
    }
}

impl<R: Seek> Seek for From<R> {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        let to = match to {
            SeekFrom::Start(n) => SeekFrom::Start(n + self.start),
            other => other,
        };
        self.inner
            .seek(to)?
            .checked_sub(self.start)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "before the archive"))
    }
}

pub fn unpack_7z(archive: &Path, folder: &Path) -> Result<(), String> {
    let failed = |e: io::Error| format!("{}: {e}", archive.display());
    let mut file = File::open(archive).map_err(failed)?;
    let mut head = Vec::new();
    file.by_ref().take(SEARCHED).read_to_end(&mut head).map_err(failed)?;
    let start = head.windows(START.len()).position(|w| w == START).ok_or("no .7z archive in this file")? as u64;
    let mut from = From { inner: BufReader::with_capacity(1 << 20, file), start };
    from.seek(SeekFrom::Start(0)).map_err(failed)?;
    let mut reader = ArchiveReader::new(from, Password::empty()).map_err(|e| e.to_string())?;
    std::fs::create_dir_all(folder).map_err(|e| e.to_string())?;
    reader
        .for_each_entries(|entry, data| {
            let name = Path::new(entry.name());
            // (nothing is ever written outside the folder)
            if !name.components().all(|c| matches!(c, Component::Normal(_))) {
                return Err(io::Error::new(io::ErrorKind::InvalidData, format!("a wrong name: {}", entry.name())).into());
            }
            let to = folder.join(name);
            if entry.is_directory() {
                std::fs::create_dir_all(&to)?;
                return Ok(true);
            }
            if let Some(parent) = to.parent() {
                std::fs::create_dir_all(parent)?;
            }
            let mut out = BufWriter::with_capacity(1 << 18, File::create(&to)?);
            io::copy(data, &mut out)?;
            out.into_inner().map_err(|e| e.into_error())?;
            Ok(true)
        })
        .map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unpacks_an_archive_inside_a_program() {
        let dir = std::env::temp_dir().join(format!("unpack-7z-ok-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (file, out) = (dir.join("x.7z.exe"), dir.join("a folder"));
        // (7z's first six bytes alone, as in Git's program, are not the archive yet)
        let mut program = b"MZ the program 7z\xBC\xAF\x27\x1C and more ".to_vec();
        program.extend(include_bytes!("../tests/fixtures/small.7z"));
        std::fs::write(&file, program).unwrap();
        unpack_7z(&file, &out).unwrap();
        assert_eq!(std::fs::read_to_string(out.join("a").join("hello.txt")).unwrap(), "hello\n");
        assert_eq!(std::fs::metadata(out.join("a").join("nothing.txt")).unwrap().len(), 0);
        assert!(out.join("empty").is_dir());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_file_without_an_archive_or_a_broken_one_is_an_error() {
        let dir = std::env::temp_dir().join(format!("unpack-7z-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("x.7z.exe");
        std::fs::write(&file, b"MZ nothing here").unwrap();
        assert!(unpack_7z(&file, &dir.join("out")).unwrap_err().contains("no .7z archive"));
        let mut broken = b"MZ before it ".to_vec();
        broken.extend(START);
        broken.extend([7u8; 200]);
        std::fs::write(&file, broken).unwrap();
        assert!(unpack_7z(&file, &dir.join("out")).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
