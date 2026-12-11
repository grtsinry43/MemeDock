use super::{directory, sync_directory};
use crate::{Result, StorageError};
use memedock_domain::identity::ContentHash;
use std::{
    fs::{self, File, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
};

#[derive(Clone)]
pub struct DerivedStore {
    root: PathBuf,
}
impl DerivedStore {
    pub fn remove_for(&self, hash: ContentHash) -> Result<()> {
        for path in [
            self.thumbnail_path(hash),
            self.preview_path(hash),
            self.source_preview_path(hash),
        ] {
            match fs::remove_file(path) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e.into()),
            }
        }
        sync_directory(&self.root)
    }
    pub fn bytes_used(&self, cancelled: impl FnMut() -> bool) -> Result<u64> {
        super::directory_bytes(&self.root, cancelled)
    }

    /// No encoders are active during startup. Keep unknown files untouched.
    pub fn discard_abandoned_publications(&self) -> Result<()> {
        directory(&self.root)?;
        for entry in fs::read_dir(&self.root)? {
            let entry = entry?;
            if entry.file_type()?.is_file()
                && entry
                    .file_name()
                    .to_str()
                    .and_then(|name| name.strip_suffix(".part"))
                    .is_some_and(|name| {
                        name.parse::<memedock_domain::identity::OperationId>()
                            .is_ok()
                    })
            {
                fs::remove_file(entry.path())?;
            }
        }
        sync_directory(&self.root)
    }
    pub fn open(root: &Path) -> Result<Self> {
        directory(&root.join("thumbnails"))?;
        Ok(Self {
            root: root.join("thumbnails"),
        })
    }
    pub fn thumbnail_path(&self, hash: ContentHash) -> PathBuf {
        self.root.join(format!("thumb-v1-256-{hash}.png"))
    }
    pub fn preview_path(&self, hash: ContentHash) -> PathBuf {
        self.root.join(format!("preview-v1-1280-{hash}.png"))
    }
    pub fn source_preview_path(&self, hash: ContentHash) -> PathBuf {
        self.root.join(format!("telegram-{hash}.png"))
    }
    pub fn source_preview_ready(&self, hash: ContentHash) -> Result<bool> {
        stored_file(&self.source_preview_path(hash))
    }
    pub fn source_animated_preview_path(&self, hash: ContentHash) -> PathBuf {
        self.root.join(format!("telegram-{hash}.webp"))
    }
    pub fn source_animated_preview_ready(&self, hash: ContentHash) -> Result<bool> {
        stored_file(&self.source_animated_preview_path(hash))
    }
    /// Only source previews participate in this bounded, disposable cache.
    pub fn trim_source_previews(&self, max_bytes: u64) -> Result<()> {
        let mut entries = Vec::new();
        let mut bytes = 0u64;
        for entry in fs::read_dir(&self.root)? {
            let entry = entry?;
            let name = entry.file_name();
            let Some(hash) = name
                .to_str()
                .and_then(|v| v.strip_prefix("telegram-"))
                .and_then(|v| v.strip_suffix(".png").or_else(|| v.strip_suffix(".webp")))
            else {
                continue;
            };
            if hash.parse::<ContentHash>().is_err() || !entry.file_type()?.is_file() {
                continue;
            }
            let metadata = entry.metadata()?;
            bytes = bytes.saturating_add(metadata.len());
            entries.push((metadata.modified()?, entry.path(), metadata.len()));
        }
        entries.sort_by_key(|entry| entry.0);
        for (_, path, size) in entries {
            if bytes <= max_bytes {
                break;
            }
            fs::remove_file(path)?;
            bytes = bytes.saturating_sub(size);
        }
        Ok(())
    }
    pub fn ready(&self, hash: ContentHash) -> Result<bool> {
        stored_file(&self.thumbnail_path(hash))
    }
    pub fn preview_ready(&self, hash: ContentHash) -> Result<bool> {
        stored_file(&self.preview_path(hash))
    }
    /// The encoder writes directly to a file inside this store. No whole encoded-image buffer.
    pub fn publish(
        &self,
        output: &Path,
        encode: impl FnOnce(&mut File) -> Result<()>,
    ) -> Result<PathBuf> {
        let output = self.contained(output)?;
        match fs::symlink_metadata(&output) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                return Err(StorageError::Integrity("unsafe derived file"));
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        directory(&self.root)?;
        let temp = self.root.join(format!("{}.part", uuid::Uuid::now_v7()));
        let result = (|| {
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&temp)?;
            encode(&mut file)?;
            file.flush()?;
            file.sync_all()?;
            super::replace(&temp, &output)?;
            sync_directory(&self.root)?;
            Ok(output)
        })();
        if result.is_err() {
            match fs::remove_file(&temp) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(cleanup) => {
                    return Err(StorageError::Cleanup {
                        source: Box::new(
                            result
                                .err()
                                .ok_or(StorageError::Integrity("missing publication error"))?,
                        ),
                        cleanup,
                    });
                }
            }
        }
        result
    }

    fn contained(&self, output: &Path) -> Result<PathBuf> {
        let Some(name) = output.file_name().and_then(|name| name.to_str()) else {
            return Err(StorageError::Integrity("unsafe derived path"));
        };
        if name.is_empty() || name.contains('/') || name.contains('\\') {
            return Err(StorageError::Integrity("unsafe derived path"));
        }
        let full = self.root.join(name);
        if output != full {
            return Err(StorageError::Integrity("unsafe derived path"));
        }
        Ok(full)
    }
}

fn stored_file(path: &Path) -> Result<bool> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e.into()),
    };
    if !metadata.is_file() || metadata.file_type().is_symlink() {
        return Err(StorageError::Integrity("unsafe derived file"));
    }
    Ok(metadata.len() > 0)
}
