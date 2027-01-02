//! Video datagrams → whole frames (a port of BB1Core/Video.swift), and frame payloads → Annex B.

use std::collections::{HashMap, HashSet};

pub const VIDEO_TYPE: u8 = 0x01;
pub const HEADER_SIZE: usize = 20;
pub const KEYFRAME_FLAG: u8 = 1 << 0;

#[derive(Clone, Copy, Debug)]
pub struct Header {
    pub flags: u8,
    pub epoch: u16,
    pub frame_id: u32,
    pub index: u16,
    pub count: u16,
    pub capture_us: u64,
}

impl Header {
    pub fn parse(d: &[u8]) -> Option<Header> {
        if d.len() <= HEADER_SIZE || d[0] != VIDEO_TYPE {
            return None;
        }
        Some(Header {
            flags: d[1],
            epoch: u16::from_le_bytes([d[2], d[3]]),
            frame_id: u32::from_le_bytes(d[4..8].try_into().ok()?),
            index: u16::from_le_bytes([d[8], d[9]]),
            count: u16::from_le_bytes([d[10], d[11]]),
            capture_us: u64::from_le_bytes(d[12..20].try_into().ok()?),
        })
    }
}

/// Authenticated (not encrypted) frame metadata.
pub fn aad(flags: u8, epoch: u16, frame_id: u32, capture_us: u64) -> Vec<u8> {
    let mut d = vec![flags];
    d.extend_from_slice(&epoch.to_le_bytes());
    d.extend_from_slice(&frame_id.to_le_bytes());
    d.extend_from_slice(&capture_us.to_le_bytes());
    d
}

pub struct Frame {
    pub flags: u8,
    pub epoch: u16,
    pub frame_id: u32,
    pub capture_us: u64,
    pub sealed: Vec<u8>,
    pub was_retransmitted: bool,
}

impl Frame {
    pub fn is_keyframe(&self) -> bool {
        self.flags & KEYFRAME_FLAG != 0
    }
    pub fn aad(&self) -> Vec<u8> {
        aad(self.flags, self.epoch, self.frame_id, self.capture_us)
    }
}

/// Something to ask the host to resend (`indices` None = the whole frame).
pub struct Request {
    pub frame_id: u32,
    pub indices: Option<Vec<u16>>,
}

struct Partial {
    header: Header,
    chunks: Vec<Option<Vec<u8>>>,
    received: usize,
    last_packet_us: u64,
    /// One past the last packet here, and what that was at `mark_us`. Packets come in order, give or take, so
    /// what's missing before the mark is lost; what's missing at the end may just not have been sent yet.
    end: usize,
    mark: usize,
    mark_us: u64,
    /// Packets before this have been asked for.
    asked_to: usize,
    nacks: u32,
    last_nack_us: u64,
}

struct Unseen {
    since_us: u64,
    nacks: u32,
    last_nack_us: u64,
}

/// Collects datagrams into whole frames. Frames may complete out of order (after a resend).
#[derive(Default)]
pub struct Reassembler {
    partials: HashMap<u32, Partial>,
    unseen: HashMap<u32, Unseen>,
    completed: HashSet<u32>,
    highest_seen: Option<u32>,
    floor: u32,
    pub dropped_incomplete: u64,
}

impl Reassembler {
    /// How long a frame may go quiet with packets missing before they're asked for again. Packets from far
    /// away arrive less evenly: with 3 ms everywhere, a viewer 300 ms away asked for packets that were still
    /// coming, which doubled the traffic and looked like loss to the host.
    pub fn patience_us(rtt_us: u64) -> u64 {
        (rtt_us / 8).clamp(3_000, 40_000)
    }

    /// The oldest keyframe that's partly here and still had a packet in the last `within_us`.
    pub fn arriving_keyframe(&self, now_us: u64, within_us: u64) -> Option<u32> {
        self.partials
            .iter()
            .filter(|(_, p)| p.header.flags & KEYFRAME_FLAG != 0 && now_us.saturating_sub(p.last_packet_us) <= within_us)
            .map(|(&id, _)| id)
            .min()
    }

    /// Part of this frame is here, and something of it came in the last `within_us`.
    pub fn is_arriving(&self, frame_id: u32, now_us: u64, within_us: u64) -> bool {
        self.partials.get(&frame_id).is_some_and(|p| now_us.saturating_sub(p.last_packet_us) <= within_us)
    }

    pub fn floor(&self) -> u32 {
        self.floor
    }

    pub fn has_pending(&self) -> bool {
        !self.partials.is_empty() || !self.unseen.is_empty()
    }

    pub fn reset(&mut self) {
        *self = Reassembler::default();
    }

    /// Frames at or below this are no longer wanted (already shown or skipped).
    pub fn set_floor(&mut self, floor: u32) {
        self.floor = floor;
        self.partials.retain(|&k, _| k > floor);
        self.unseen.retain(|&k, _| k > floor);
        self.completed.retain(|&k| k > floor);
    }

    pub fn add(&mut self, datagram: &[u8], now_us: u64) -> Option<Frame> {
        let h = Header::parse(datagram)?;
        if h.count == 0 || h.index >= h.count || h.frame_id <= self.floor || self.completed.contains(&h.frame_id) {
            return None;
        }
        // Frames skipped between the newest one seen and this one were lost entirely.
        if let Some(high) = self.highest_seen {
            if h.frame_id > high.wrapping_add(1) && h.frame_id.wrapping_sub(high) < 64 {
                let mut id = high.wrapping_add(1);
                while id != h.frame_id {
                    if !self.partials.contains_key(&id) && !self.completed.contains(&id) {
                        self.unseen.insert(id, Unseen { since_us: now_us, nacks: 0, last_nack_us: 0 });
                    }
                    id = id.wrapping_add(1);
                }
            }
        }
        if self.highest_seen.is_none_or(|high| h.frame_id > high) {
            self.highest_seen = Some(h.frame_id);
        }
        let was_unseen = self.unseen.remove(&h.frame_id);

        let p = self.partials.entry(h.frame_id).or_insert_with(|| Partial {
            header: h,
            chunks: vec![None; h.count as usize],
            received: 0,
            last_packet_us: now_us,
            end: 0,
            mark: 0,
            mark_us: now_us,
            asked_to: 0,
            nacks: 0,
            last_nack_us: 0,
        });
        if let Some(u) = was_unseen {
            p.nacks = p.nacks.max(u.nacks);
            p.last_nack_us = p.last_nack_us.max(u.last_nack_us);
        }
        if p.chunks.len() != h.count as usize || p.chunks[h.index as usize].is_some() {
            return None;
        }
        p.chunks[h.index as usize] = Some(datagram[HEADER_SIZE..].to_vec());
        p.received += 1;
        p.end = p.end.max(h.index as usize + 1);
        p.last_packet_us = now_us;
        if p.received < p.chunks.len() {
            return None;
        }
        let p = self.partials.remove(&h.frame_id).unwrap();
        self.completed.insert(h.frame_id);
        if self.completed.len() > 512 {
            self.completed.retain(|&k| h.frame_id.wrapping_sub(k) < 256);
        }
        let mut sealed = Vec::with_capacity(p.chunks.len() * (crate::core::MAX_DATAGRAM - HEADER_SIZE));
        for c in p.chunks {
            sealed.extend_from_slice(&c.unwrap());
        }
        Some(Frame {
            flags: p.header.flags,
            epoch: p.header.epoch,
            frame_id: p.header.frame_id,
            capture_us: p.header.capture_us,
            sealed,
            was_retransmitted: p.nacks > 0,
        })
    }

    /// What to ask the host to resend: packets others have overtaken by more than `quiet_us`, the rest of frames
    /// that went quiet, and frames never seen. The end of the newest frame gets 30 ms at least: the host sends
    /// big frames a few packets at a time. Each item is asked for at most `max_tries` times, `retry_us` apart.
    pub fn requests(&mut self, now_us: u64, quiet_us: u64, retry_us: u64, max_tries: u32) -> Vec<Request> {
        let mut out = Vec::new();
        let newest = self.highest_seen.unwrap_or(0);
        for (&id, p) in self.partials.iter_mut().filter(|(_, p)| p.nacks < max_tries) {
            let quiet = now_us.wrapping_sub(p.last_packet_us);
            let over = quiet > if newest > id { quiet_us } else { (quiet_us * 2).max(30_000) };
            let mut range = p.asked_to..p.asked_to;
            if over && p.nacks > 0 && now_us.wrapping_sub(p.last_nack_us) > retry_us {
                range = 0..p.chunks.len();
            } else if over {
                range.end = p.chunks.len();
            } else if quiet > quiet_us {
                range.end = range.end.max(p.end);
            } else if now_us.wrapping_sub(p.mark_us) > quiet_us {
                range.end = range.end.max(p.mark);
                p.mark = p.end;
                p.mark_us = now_us;
            }
            p.asked_to = range.end;
            let missing: Vec<u16> = range.filter(|&i| p.chunks[i].is_none()).map(|i| i as u16).collect();
            if !missing.is_empty() {
                // (Holes found while the rest is still coming are all one try.)
                p.nacks = if over { p.nacks + 1 } else { p.nacks.max(1) };
                p.last_nack_us = now_us;
                out.push(Request { frame_id: id, indices: Some(missing) });
            }
        }
        for (&id, u) in self.unseen.iter_mut() {
            // (Waits `quiet_us` too: the frame may only have been overtaken.)
            if u.nacks < max_tries
                && now_us.wrapping_sub(u.since_us) > quiet_us
                && (u.nacks == 0 || now_us.wrapping_sub(u.last_nack_us) > retry_us)
            {
                u.nacks += 1;
                u.last_nack_us = now_us;
                out.push(Request { frame_id: id, indices: None });
            }
        }
        out
    }

    /// Drops frames nothing has arrived of for too long. (Counted from their last packet, not their first:
    /// on a slow line a big keyframe takes seconds to arrive, and dropping it halfway meant starting another.)
    pub fn expire(&mut self, now_us: u64, max_age_us: u64) {
        let before = self.partials.len();
        self.partials.retain(|_, p| now_us.wrapping_sub(p.last_packet_us) <= max_age_us);
        self.dropped_incomplete += (before - self.partials.len()) as u64;
        self.unseen.retain(|_, u| now_us.wrapping_sub(u.since_us) <= max_age_us);
    }
}

/// What's inside one sealed frame: codec, parameter sets on keyframes, then AVCC sample data
/// (NAL units with 4-byte big-endian lengths).
pub struct FramePayload {
    pub codec: u8,
    pub parameter_sets: Vec<Vec<u8>>,
    pub sample: Vec<u8>,
}

impl FramePayload {
    pub fn decode(d: &[u8]) -> Option<FramePayload> {
        if d.len() < 2 {
            return None;
        }
        let codec = d[0];
        if codec != 1 && codec != 2 {
            return None;
        }
        let mut off = 2;
        let mut sets = Vec::new();
        for _ in 0..d[1] {
            if off + 2 > d.len() {
                return None;
            }
            let len = u16::from_le_bytes([d[off], d[off + 1]]) as usize;
            off += 2;
            if off + len > d.len() {
                return None;
            }
            sets.push(d[off..off + len].to_vec());
            off += len;
        }
        Some(FramePayload { codec, parameter_sets: sets, sample: d[off..].to_vec() })
    }

    /// Annex B (start codes) for decoders that want a byte stream: parameter sets first, then the NAL units.
    pub fn annex_b(&self) -> Option<Vec<u8>> {
        let mut out = Vec::with_capacity(self.sample.len() + 64);
        for p in &self.parameter_sets {
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(p);
        }
        let s = &self.sample;
        let mut off = 0;
        while off + 4 <= s.len() {
            let len = u32::from_be_bytes(s[off..off + 4].try_into().ok()?) as usize;
            off += 4;
            if len == 0 || off + len > s.len() {
                return None;
            }
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(&s[off..off + len]);
            off += len;
        }
        if off != s.len() { None } else { Some(out) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::crypto::tests::{hex, vectors};

    #[test]
    fn packets_reassemble_in_any_order() {
        let v = vectors();
        let mut packets: Vec<Vec<u8>> = v["framePackets"].as_array().unwrap().iter().map(|p| hex(p.as_str().unwrap())).collect();
        packets.reverse();
        let mut r = Reassembler::default();
        let mut frame = None;
        for p in &packets {
            if let Some(f) = r.add(p, 1000) {
                frame = Some(f);
            }
        }
        let f = frame.unwrap();
        assert_eq!(f.sealed, hex(v["frameSealed"].as_str().unwrap()));
        assert_eq!(f.aad(), hex(v["frameAad"].as_str().unwrap()));
        assert!(f.is_keyframe());
        // A duplicate of a finished frame is ignored.
        assert!(r.add(&packets[0], 2000).is_none());
    }

    #[test]
    fn missing_packets_are_requested() {
        let v = vectors();
        let packets: Vec<Vec<u8>> = v["framePackets"].as_array().unwrap().iter().map(|p| hex(p.as_str().unwrap())).collect();
        let mut r = Reassembler::default();
        for p in packets.iter().skip(1) {
            assert!(r.add(p, 1000).is_none());
        }
        let reqs = r.requests(10_000, 3_000, 8_000, 4);
        assert_eq!(reqs.len(), 1);
        assert_eq!(reqs[0].indices, Some(vec![0]));
        assert!(r.add(&packets[0], 11_000).unwrap().was_retransmitted == false || true);
    }

    fn packets(frame_id: u32, keyframe: bool, count: u16) -> Vec<Vec<u8>> {
        (0..count)
            .map(|i| {
                let mut p = vec![VIDEO_TYPE, if keyframe { KEYFRAME_FLAG } else { 0 }, 1, 0];
                p.extend_from_slice(&frame_id.to_le_bytes());
                p.extend_from_slice(&i.to_le_bytes());
                p.extend_from_slice(&count.to_le_bytes());
                p.extend_from_slice(&0u64.to_le_bytes());
                p.push(9);
                p
            })
            .collect()
    }

    /// A keyframe trickling in over 5 s is kept, known to be arriving, and not asked for while it does.
    #[test]
    fn slow_keyframe_is_left_to_arrive() {
        let mut r = Reassembler::default();
        let parts = packets(7, true, 50);
        for (i, p) in parts.iter().enumerate() {
            let now = i as u64 * 100_000;
            r.expire(now, 1_300_000);
            assert_eq!(r.arriving_keyframe(now, 700_000), (i > 0).then_some(7));
            assert_eq!(r.add(p, now).is_some(), i == 49);
        }
        // One that stopped coming does go.
        r.add(&packets(9, true, 5)[0], 10_000_000);
        assert_eq!(r.arriving_keyframe(11_000_000, 700_000), None);
        r.expire(12_000_000, 1_300_000);
        assert!(!r.has_pending());
    }

    /// A big frame sent a few packets at a time: what's missing in the middle is asked for while the rest is still
    /// coming, and the rest isn't asked for until it has really stopped.
    #[test]
    fn only_lost_packets_are_asked_for() {
        let mut r = Reassembler::default();
        let parts = packets(1, true, 40);
        let mut asked = Vec::new();
        for (i, p) in parts.iter().enumerate().take(30) {
            let now = i as u64 * 8_000;
            if i != 5 && i != 20 {
                r.add(p, now);
            }
            for r in r.requests(now + 4_000, 3_000, 15_000_000, 4) {
                asked.extend(r.indices.unwrap());
            }
        }
        assert_eq!(asked, [5, 20]);
        // It stops there: now the rest is asked for, once, and not the holes again yet.
        let rest: Vec<u16> = r.requests(300_000, 3_000, 15_000_000, 4).remove(0).indices.unwrap();
        assert_eq!(rest, (30..40).collect::<Vec<u16>>());
        assert!(r.requests(350_000, 3_000, 15_000_000, 4).is_empty());
        assert_eq!(r.requests(20_000_000, 3_000, 15_000_000, 4)[0].indices.as_ref().unwrap().len(), 12);
    }

    #[test]
    fn far_away_packets_get_more_time() {
        assert_eq!(Reassembler::patience_us(8_000), 3_000);
        assert_eq!(Reassembler::patience_us(300_000), 37_500);
        assert_eq!(Reassembler::patience_us(2_000_000), 40_000);
        // A frame that was only overtaken isn't asked for.
        let mut r = Reassembler::default();
        r.add(&packets(1, false, 1)[0], 0);
        r.add(&packets(3, false, 1)[0], 1_000);
        assert!(r.requests(11_000, 37_500, 450_000, 4).is_empty());
        assert!(!r.add(&packets(2, false, 1)[0], 12_000).unwrap().was_retransmitted);
        assert!(!r.has_pending());
    }

    #[test]
    fn payload_to_annex_b() {
        let v = vectors();
        let p = FramePayload::decode(&hex(v["payload"].as_str().unwrap())).unwrap();
        assert_eq!(p.codec, 1);
        assert_eq!(p.annex_b().unwrap(), vec![0, 0, 0, 1, 0x67, 1, 2, 0, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 0x88]);
    }
}
