#[inline]
pub fn var_uint(out: &mut Vec<u8>, mut n: u64) {
    while n >= 0x80 {
        out.push((n as u8 & 0x7F) | 0x80);
        n >>= 7;
    }
    out.push(n as u8);
}

pub fn var_int(out: &mut Vec<u8>, n: i64) {
    let sign = if n < 0 { 0x40u8 } else { 0 };
    let abs = n.unsigned_abs();
    if abs < 64 {
        out.push(sign | abs as u8);
    } else {
        out.push(0x80 | sign | (abs as u8 & 0x3F));
        var_uint(out, abs >> 6);
    }
}

#[inline]
pub fn var_bytes(out: &mut Vec<u8>, b: &[u8]) {
    var_uint(out, b.len() as u64);
    out.extend_from_slice(b);
}
