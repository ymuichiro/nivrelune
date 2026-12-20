use crate::timeline::{Packet, Timeline, LIVE, READY};
use std::collections::VecDeque;
use std::sync::atomic::Ordering::SeqCst;

struct Rig {
    line: Timeline,
    pending: VecDeque<Packet>,
}

impl Rig {
    fn new() -> Self {
        let line = Timeline::new();
        assert!(unsafe { line.configure(48000.0, 6) });
        line.generation.fetch_add(1, SeqCst);
        line.mode.store(READY, SeqCst);
        Self {
            line,
            pending: VecDeque::new(),
        }
    }
    fn step(&mut self, n: usize) -> [f32; 384] {
        unsafe {
            self.line.ingest(&[0.25; 385][..n]);
        }
        while let Some(p) = self.line.requests.front() {
            self.line.requests.pop();
            assert_eq!(p.generation, self.line.generation.load(SeqCst));
            self.pending.push_back(p);
            if self.pending.len() > 3 {
                let mut answer = self.pending.pop_front().unwrap();
                answer.x.fill(-0.25);
                assert!(self.line.results.push(answer));
            }
        }
        let mut block = [0.0; 384];
        unsafe {
            self.line.play(&mut block);
        }
        block
    }
}

#[test]
fn drift_in_both_directions() {
    let blocks = if cfg!(debug_assertions) { 750 } else { 225_000 };
    for ppm in [-120, 120] {
        let mut r = Rig::new();
        let mut fraction = 0;
        for b in 0..blocks {
            fraction += ppm * 384;
            let samples = 384 + fraction / 1_000_000;
            fraction %= 1_000_000;
            let output = r.step(samples as usize);
            if b >= 8 {
                assert_eq!(r.line.mode.load(SeqCst), LIVE);
                assert!(output.iter().all(|x| (x + 0.25).abs() <= 0.0001));
            }
        }
        assert_eq!(r.line.missing.load(SeqCst), 0);
        assert_eq!(r.line.overdue.load(SeqCst), 0);
        assert_eq!(r.line.inputs.load(SeqCst), blocks);
        assert_eq!(r.line.outputs.load(SeqCst), blocks);
    }
}

#[test]
fn paired_take_is_aligned_one_shot_and_cancelable() {
    let mut r = Rig::new();
    assert!(!unsafe { r.line.comparison_start() });
    for _ in 0..20 {
        r.step(384);
    }
    assert!(unsafe { r.line.comparison_start() });
    for _ in 0..650 {
        r.step(384);
    }
    let mut raw = vec![0.0; 240000];
    let mut wet = raw.clone();
    assert_eq!(
        unsafe { r.line.comparison_take(&mut raw, &mut wet) },
        240000
    );
    assert!(raw.iter().all(|x| (x - 0.25).abs() <= 0.0001));
    assert!(wet.iter().all(|x| (x + 0.25).abs() <= 0.0001));
    assert_eq!(unsafe { r.line.comparison_take(&mut raw, &mut wet) }, 0);
    assert!(unsafe { r.line.comparison_start() });
    for _ in 0..20 {
        r.step(384);
    }
    unsafe {
        r.line.comparison_cancel();
    }
    r.step(384);
    assert_eq!(unsafe { r.line.comparison_progress() }, 0);
    assert_eq!(unsafe { r.line.comparison_take(&mut raw, &mut wet) }, 0);
    unsafe {
        r.line.mute(true);
    }
    assert!(r.step(384).iter().all(|&v| v == 0.0));
    assert!(!unsafe { r.line.comparison_start() });
}
