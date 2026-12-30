//! Length-delimited UTF-8 fields. A single request per worker keeps stdin open
//! as a liveness signal. Never allocate from an unchecked length.
use std::io;

pub(super) const MAX_REQUEST: usize = 2 * 1024 * 1024;

pub(super) fn field(buf: &mut Vec<u8>, value: &str) -> io::Result<()> {
    let len = u32::try_from(value.len()).map_err(|_| io::ErrorKind::InvalidInput)?;
    buf.extend_from_slice(&len.to_be_bytes());
    buf.extend_from_slice(value.as_bytes());
    Ok(())
}

pub(super) fn read<'a>(frame: &mut &'a [u8]) -> io::Result<&'a str> {
    let (n, rest) = frame
        .split_first_chunk::<4>()
        .ok_or(io::ErrorKind::InvalidData)?;
    *frame = rest;
    let data = frame
        .split_off(..u32::from_be_bytes(*n) as usize)
        .ok_or(io::ErrorKind::InvalidData)?;
    std::str::from_utf8(data).map_err(|_| io::ErrorKind::InvalidData.into())
}
