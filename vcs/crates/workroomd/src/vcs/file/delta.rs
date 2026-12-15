//! Version 8 writes: replace ordered, disjoint byte ranges of the file the caller loaded.

use super::{FileError, MAX_READ_BYTES, hash_reader, sha256_hex, unsupported};
use std::io::Read;

pub(super) const MAX_BODY: usize = 64 * 1024;
const MAX_EDITS: usize = 128;

struct Edit<'a> {
    start: usize,
    end: usize,
    replacement: &'a [u8],
}

pub(super) struct Delta<'a> {
    edits: Vec<Edit<'a>>,
    base_size: usize,
    pub(super) size: usize,
    pub(super) sha256: &'a str,
}

impl<'a> Delta<'a> {
    /// Each header is three big-endian u32s: original start, exclusive end and
    /// replacement length. `parse` in the parent caps the body and final size.
    pub(super) fn parse(
        mut body: &'a [u8],
        size: usize,
        sha256: &'a str,
    ) -> Result<Self, FileError> {
        let mut edits = Vec::new();
        let mut cursor = 0;
        let mut remaining = size;
        loop {
            if edits.len() == MAX_EDITS {
                return Err(unsupported("too many delta edits"));
            }
            let start = number(&mut body)?;
            let end = number(&mut body)?;
            let count = number(&mut body)?;
            if start < cursor || end < start || end > MAX_READ_BYTES as usize {
                return Err(unsupported("invalid delta range"));
            }
            let (replacement, rest) = body
                .split_at_checked(count)
                .ok_or_else(|| unsupported("truncated delta replacement"))?;
            remaining = remaining
                .checked_sub(start - cursor)
                .and_then(|n| n.checked_sub(count))
                .ok_or_else(|| unsupported("delta exceeds target size"))?;
            edits.push(Edit {
                start,
                end,
                replacement,
            });
            cursor = end;
            body = rest;
            if body.is_empty() {
                break;
            }
        }
        // The rest is the unchanged tail, so we know the only possible base
        // length even on a retry. Both terms are bounded by MAX_READ_BYTES.
        let base_size = cursor + remaining;
        if base_size > MAX_READ_BYTES as usize {
            return Err(FileError::TooLarge("delta base exceeds size limit".into()));
        }
        Ok(Self {
            edits,
            base_size,
            size,
            sha256,
        })
    }

    /// Keep at most a base or a retry's target, plus one byte to detect growth.
    /// A larger file still needs its whole hash for Conflict. Hash the prefix
    /// and stream the rest from the same descriptor, without seeking or reopening.
    pub(super) fn read_base(&self, file: &mut impl Read) -> Result<(String, Vec<u8>), FileError> {
        let limit = self.base_size.max(self.size) + 1;
        let mut bytes = Vec::with_capacity(limit);
        file.by_ref().take(limit as u64).read_to_end(&mut bytes)?;
        let hash = if bytes.len() == limit {
            hash_reader(&mut bytes.as_slice().chain(file))?
        } else {
            sha256_hex(&bytes)
        };
        Ok((hash, bytes))
    }

    pub(super) fn apply(&self, base: &[u8]) -> Result<Vec<u8>, FileError> {
        if base.len() != self.base_size {
            return Err(unsupported("delta does not fit the base file"));
        }
        let mut bytes = Vec::with_capacity(self.size);
        let mut cursor = 0;
        for edit in &self.edits {
            bytes.extend_from_slice(&base[cursor..edit.start]);
            bytes.extend_from_slice(edit.replacement);
            cursor = edit.end;
        }
        bytes.extend_from_slice(&base[cursor..]);
        if bytes.len() != self.size || sha256_hex(&bytes) != self.sha256 {
            return Err(unsupported("delta target size or hash mismatch"));
        }
        Ok(bytes)
    }
}

fn number(body: &mut &[u8]) -> Result<usize, FileError> {
    let (word, rest) = body
        .split_first_chunk::<4>()
        .ok_or_else(|| unsupported("truncated delta header"))?;
    *body = rest;
    Ok(u32::from_be_bytes(*word) as usize)
}
